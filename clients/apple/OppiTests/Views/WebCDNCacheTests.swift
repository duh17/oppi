import Foundation
import Network
import Testing
import UIKit
import WebKit

@testable import Oppi

// MARK: - Policy, version matching, and HTML rewriter unit tests

@Suite("Sandbox web CDN: fetch policy, version matching, cache, HTML rewrite, import-map merge")
struct SandboxWebCDNCacheUnitTests {

    // MARK: Fetch policy

    @Test("policy accepts pinned URLs across all four CDN hosts", arguments: [
        "oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js",
        "oppi-cdn://unpkg.com/three@0.160.0",
        "oppi-cdn://unpkg.com/@scope/pkg@1.2.3-beta.1/dist/index.mjs",
        "oppi-cdn://cdn.jsdelivr.net/npm/d3@7.9.0/+esm",
        "oppi-cdn://cdn.jsdelivr.net/npm/d3-array@3.2.4/+esm",
        "oppi-cdn://cdn.jsdelivr.net/npm/@floating-ui/dom@1.6.12/dist/floating-ui.dom.esm.js",
        "oppi-cdn://esm.sh/three@0.160.0",
        "oppi-cdn://esm.sh/v135/three@0.160.0/es2022/three.mjs",
        "oppi-cdn://esm.sh/stable/lil-gui@0.20.0",
        "oppi-cdn://esm.sh/d3@7.9.0?bundle",
        "oppi-cdn://esm.sh/d3@7.9.0?bundle=true&target=es2022",
        "oppi-cdn://esm.sh/react-dom@18.3.1?deps=react@18.3.1&external=react",
        "oppi-cdn://esm.sh/react-dom@18.3.1?deps=react@18.3.1,@scope/pkg@1.2.3-beta.1&external=react,@scope/pkg",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/three.js/0.187.0/three.module.min.js",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/three.js/r128/three.min.js",
    ])
    func policyAcceptsPinnedURLs(raw: String) throws {
        let url = try #require(URL(string: raw))
        guard case .allowed(let validated) = SandboxWebCDNPolicy.validate(oppiCDNURL: url) else {
            Issue.record("Expected .allowed for \(raw), got \(SandboxWebCDNPolicy.validate(oppiCDNURL: url))")
            return
        }
        #expect(validated.httpsURL.scheme == "https")
        #expect(validated.oppiCDNURL.scheme == SandboxWebHost.cdnScheme)
        #expect(SandboxWebCDNPolicy.validate(httpsURL: validated.httpsURL) == .allowed(validated))
    }

    @Test("policy marks unpinned CDN addresses as .unpinned (never fetchable)", arguments: [
        "oppi-cdn://unpkg.com/three",
        "oppi-cdn://unpkg.com/three/build/three.module.js",
        "oppi-cdn://unpkg.com/three@latest/build/three.module.js",
        "oppi-cdn://unpkg.com/three@0.160/build/three.module.js",
        "oppi-cdn://unpkg.com/three@0.160.x/build/three.module.js",
        "oppi-cdn://unpkg.com/three@next/build/three.module.js",
        "oppi-cdn://cdn.jsdelivr.net/npm/d3@7/+esm",
        "oppi-cdn://cdn.jsdelivr.net/npm/d3@latest/+esm",
        "oppi-cdn://esm.sh/d3@7",
        "oppi-cdn://esm.sh/three@0.160/addons/controls/OrbitControls",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/Chart.js/latest/chart.umd.min.js",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/Chart.js/4/chart.umd.min.js",
    ])
    func policyFlagsUnpinnedAddresses(raw: String) throws {
        let url = try #require(URL(string: raw))
        guard case .unpinned = SandboxWebCDNPolicy.validate(oppiCDNURL: url) else {
            Issue.record("Expected .unpinned for \(raw), got \(SandboxWebCDNPolicy.validate(oppiCDNURL: url))")
            return
        }
    }

    @Test("policy refuses ranges, disallowed hosts, schemes, queries, fragments, encoding, and long paths", arguments: [
        // Wrong scheme or host
        "https://unpkg.com/three@0.160.0/build/three.module.js",
        "oppi-cdn://example.com/three@0.160.0/build/three.module.js",
        "oppi-cdn://evil.unpkg.com/three@0.160.0/build/three.module.js",
        "oppi-cdn://unpkg.com:8443/three@0.160.0/build/three.module.js",
        "oppi-cdn://user@unpkg.com/three@0.160.0/build/three.module.js",
        // Ranges / wildcards in version
        "oppi-cdn://unpkg.com/three@^0.160.0/build/three.module.js",
        "oppi-cdn://unpkg.com/three@~0.160.0/build/three.module.js",
        "oppi-cdn://unpkg.com/three@*/build/three.module.js",
        // Fragments
        "oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js#frag",
        "oppi-cdn://esm.sh/three@0.160.0#frag",
        // Queries on non-esm.sh hosts
        "oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js?module",
        "oppi-cdn://cdn.jsdelivr.net/npm/d3@7.9.0/+esm?d=secret",
        "oppi-cdn://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js?v=1",
        // Disallowed esm.sh query keys, bad values, duplicates, or encoding
        "oppi-cdn://esm.sh/three@0.160.0?exfil=secret",
        "oppi-cdn://esm.sh/three@0.160.0?target=ES2022_BAD!",
        "oppi-cdn://esm.sh/three@0.160.0?bundle=false",
        "oppi-cdn://esm.sh/three@0.160.0?target=es2022&target=esnext",
        "oppi-cdn://esm.sh/three@0.160.0?deps=foo@^1.0.0",
        "oppi-cdn://esm.sh/three@0.160.0?deps=react@latest",
        "oppi-cdn://esm.sh/three@0.160.0?deps=react@18",
        "oppi-cdn://esm.sh/three@0.160.0?deps=react",
        "oppi-cdn://esm.sh/three@0.160.0?deps=@scope/pkg",
        "oppi-cdn://esm.sh/three@0.160.0?deps=react@18.3.1,",
        "oppi-cdn://esm.sh/three@0.160.0?deps=,react@18.3.1",
        "oppi-cdn://esm.sh/three@0.160.0?deps=UPPER@1.0.0",
        "oppi-cdn://esm.sh/three@0.160.0?deps=a/b/c@1.0.0",
        "oppi-cdn://esm.sh/three@0.160.0?external=a%20b",
        "oppi-cdn://esm.sh/three@0.160.0?external=SECRET",
        "oppi-cdn://esm.sh/three@0.160.0?external=SECRET/foo",
        "oppi-cdn://esm.sh/three@0.160.0?external=react@18.3.1",
        "oppi-cdn://esm.sh/three@0.160.0?external=react@latest",
        "oppi-cdn://esm.sh/three@0.160.0?external=react,",
        "oppi-cdn://esm.sh/three@0.160.0?external=,react",
        "oppi-cdn://esm.sh/three@0.160.0?external=a/b/c",
        "oppi-cdn://esm.sh/three@0.160.0?external=a..b",
        "oppi-cdn://esm.sh/three@0.160.0?external=.hidden",
        "oppi-cdn://esm.sh/three@0.160.0?external=_priv",
        // Traversal, encoding, empty segments, non-npm jsDelivr paths
        "oppi-cdn://unpkg.com/three@0.160.0/../secret.js",
        "oppi-cdn://unpkg.com/three@0.160.0/%2e%2e/secret.js",
        "oppi-cdn://unpkg.com/three@0.160.0//build/three.module.js",
        "oppi-cdn://cdn.jsdelivr.net/gh/mrdoob/three.js@r160/build/three.module.js",
        "oppi-cdn://cdnjs.cloudflare.com/other/Chart.js/4.4.1/chart.js",
    ])
    func policyRefusesDisallowedAddresses(raw: String) throws {
        let url = try #require(URL(string: raw))
        guard case .refused = SandboxWebCDNPolicy.validate(oppiCDNURL: url) else {
            Issue.record("Expected .refused for \(raw), got \(SandboxWebCDNPolicy.validate(oppiCDNURL: url))")
            return
        }
    }

    @Test("policy enforces path length, segment length, and segment count caps")
    func policyEnforcesPathCaps() throws {
        let tooLongSegment = "oppi-cdn://unpkg.com/pkg@1.0.0/" + String(repeating: "a", count: SandboxWebCDNPolicy.maxSegmentLength + 1) + ".js"
        guard case .refused = SandboxWebCDNPolicy.validate(oppiCDNURL: try #require(URL(string: tooLongSegment))) else {
            Issue.record("Expected segment-length refusal")
            return
        }

        let tooManySegments = "oppi-cdn://unpkg.com/pkg@1.0.0/" + Array(repeating: "d", count: SandboxWebCDNPolicy.maxPathSegments).joined(separator: "/") + "/a.js"
        guard case .refused = SandboxWebCDNPolicy.validate(oppiCDNURL: try #require(URL(string: tooManySegments))) else {
            Issue.record("Expected segment-count refusal")
            return
        }

        let tooLongPath = "oppi-cdn://unpkg.com/pkg@1.0.0/" + Array(repeating: String(repeating: "a", count: 40), count: 7).joined(separator: "/")
        guard case .refused = SandboxWebCDNPolicy.validate(oppiCDNURL: try #require(URL(string: tooLongPath))) else {
            Issue.record("Expected total-path-length refusal")
            return
        }

        let tooLongQuery = "oppi-cdn://esm.sh/pkg@1.0.0?deps=" + String(repeating: "a", count: 60) + "&external=" + String(repeating: "b", count: 50)
        guard case .refused = SandboxWebCDNPolicy.validate(oppiCDNURL: try #require(URL(string: tooLongQuery))) else {
            Issue.record("Expected query-length refusal")
            return
        }
    }

    @Test("policy refuses HTML response content types and accepts JS/CSS/fonts/JSON/images")
    func policyContentTypeCheck() {
        #expect(!SandboxWebCDNPolicy.isAllowedResponseContentType("text/html"))
        #expect(!SandboxWebCDNPolicy.isAllowedResponseContentType("text/html; charset=utf-8"))
        #expect(!SandboxWebCDNPolicy.isAllowedResponseContentType("TEXT/HTML"))
        #expect(!SandboxWebCDNPolicy.isAllowedResponseContentType("application/xhtml+xml; charset=utf-8"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("text/javascript; charset=utf-8"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("application/javascript"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("text/css"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("font/woff2"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("application/json"))
        #expect(SandboxWebCDNPolicy.isAllowedResponseContentType("image/png"))
    }

    @Test("CDN URLSession configuration is strictly ephemeral with no cookies, credentials, or URLCache")
    func sessionConfigurationIsIsolated() {
        let config = SandboxWebCDNLoader.makeSessionConfiguration()
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.httpAdditionalHeaders == nil)
        #expect(config.timeoutIntervalForRequest == SandboxWebCDNPolicy.requestTimeout)
        #expect(config.timeoutIntervalForResource == SandboxWebCDNPolicy.resourceTimeout)
    }

    // MARK: Version matching

    @Test("version matching honors exact versions and cdnjs r187 == 0.187.x for three")
    func versionMatchingAndFallbackNotice() {
        #expect(SandboxWebCDN.versionsMatch(requested: "0.187.0", bundled: "0.187.0", libraryName: "three"))
        #expect(SandboxWebCDN.versionsMatch(requested: "r187", bundled: "0.187.0", libraryName: "three"))
        #expect(!SandboxWebCDN.versionsMatch(requested: "r160", bundled: "0.187.0", libraryName: "three"))
        #expect(!SandboxWebCDN.versionsMatch(requested: "0.160.0", bundled: "0.187.0", libraryName: "three"))
        #expect(!SandboxWebCDN.versionsMatch(requested: "0.187.1", bundled: "0.187.0", libraryName: "three"))
        #expect(!SandboxWebCDN.versionsMatch(requested: "r187", bundled: "0.187.0", libraryName: "other"))

        #expect(
            SandboxWebCDN.offlineFallbackNotice(libraryName: "three", requestedVersion: "0.160.0", bundledVersion: "0.187.0")
                == "Offline: using built-in three r187 instead of the r160 this page asked for."
        )
        #expect(
            SandboxWebCDN.offlineFallbackNotice(libraryName: "three", requestedVersion: "r160", bundledVersion: "0.187.0")
                == "Offline: using built-in three r187 instead of the r160 this page asked for."
        )
        #expect(
            SandboxWebCDN.offlineFallbackNotice(libraryName: "three", requestedVersion: "0.160.1", bundledVersion: "0.187.0")
                == "Offline: using built-in three r187 instead of the 0.160.1 this page asked for."
        )
        #expect(
            SandboxWebCDN.downloadLimitFallbackNotice(libraryName: "three", requestedVersion: "0.160.0", bundledVersion: "0.187.0")
                == "Download limit reached for this page: using built-in three r187 instead of r160."
        )
    }

    // MARK: On-device cache

    @Test("CDN cache persists entries atomically, evicts oldest first on size cap, and handles concurrent access")
    func cacheHitPersistenceEvictionAndConcurrency() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-cdn-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = SandboxWebCDNCache(directoryURL: dir, maxBytes: 600)
        let r1 = SandboxWebCDNCachedResponse(
            body: Data(repeating: 0x41, count: 120),
            contentType: "text/javascript; charset=utf-8",
            finalURL: try #require(URL(string: "oppi-cdn://unpkg.com/a@1.0.0/a.js"))
        )
        let r2 = SandboxWebCDNCachedResponse(
            body: Data(repeating: 0x42, count: 120),
            contentType: "text/css; charset=utf-8",
            finalURL: try #require(URL(string: "oppi-cdn://unpkg.com/b@1.0.0/b.css"))
        )
        let r3 = SandboxWebCDNCachedResponse(
            body: Data(repeating: 0x43, count: 120),
            contentType: "text/javascript; charset=utf-8",
            finalURL: try #require(URL(string: "oppi-cdn://unpkg.com/c@1.0.0/dist/c.js"))
        )

        await cache.put(canonicalKey: "https://unpkg.com/a@1.0.0/a.js", response: r1)
        await cache.put(canonicalKey: "https://unpkg.com/b@1.0.0/b.css", response: r2)
        #expect(await cache.get(canonicalKey: "https://unpkg.com/a@1.0.0/a.js") == r1)
        #expect(await cache.get(canonicalKey: "https://unpkg.com/b@1.0.0/b.css") == r2)

        // Adding r3 pushes total past 600 bytes -> oldest entry (a) evicted, b and c retained.
        await cache.put(canonicalKey: "https://unpkg.com/c@1.0.0", response: r3)
        #expect(await cache.get(canonicalKey: "https://unpkg.com/a@1.0.0/a.js") == nil)
        #expect(await cache.get(canonicalKey: "https://unpkg.com/b@1.0.0/b.css") == r2)
        #expect(await cache.get(canonicalKey: "https://unpkg.com/c@1.0.0") == r3)
        #expect(await cache.totalBytes() <= 600)

        // Fresh instance on same directory reads persisted entries with finalURL intact.
        let reloaded = SandboxWebCDNCache(directoryURL: dir, maxBytes: 600)
        #expect(await reloaded.get(canonicalKey: "https://unpkg.com/c@1.0.0") == r3)

        // Concurrent reads and writes remain safe and stay under the cap.
        let concurrentCache = SandboxWebCDNCache(directoryURL: dir, maxBytes: 4_000)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let key = "https://unpkg.com/pkg-\(i)@1.0.0/index.js"
                    let url = URL(string: "oppi-cdn://unpkg.com/pkg-\(i)@1.0.0/index.js")!
                    let entry = SandboxWebCDNCachedResponse(
                        body: Data(repeating: UInt8(i), count: 200),
                        contentType: "text/javascript",
                        finalURL: url
                    )
                    await concurrentCache.put(canonicalKey: key, response: entry)
                    _ = await concurrentCache.get(canonicalKey: key)
                }
            }
        }
        #expect(await concurrentCache.totalBytes() <= 4_000)
        #expect(await concurrentCache.entryCount() > 0)
    }

    // MARK: Native loader (redirects, MIME/size/status guards, singleflight, cache-first)

    @Test("CDN loader enforces redirect allowlist, MIME refusal, size cap, 200-only caching, and singleflight")
    func cdnLoaderEnforcesRedirectsAndGuards() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-cdn-loader-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let protocolID = UUID().uuidString
        let requestCount = CounterBox()
        MockCDNURLProtocol.register(id: protocolID) { request in
            requestCount.increment()
            // Verify no cookies or page headers are ever sent.
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(request.value(forHTTPHeaderField: "Referer") == nil)
            #expect(request.value(forHTTPHeaderField: "Origin") == nil)

            switch request.url?.absoluteString {
            case "https://unpkg.com/redir@1.0.0":
                return (302, ["Location": "https://unpkg.com/redir@1.0.0/dist/entry.js"], Data())
            case "https://unpkg.com/redir@1.0.0/dist/entry.js":
                return (200, ["Content-Type": "text/javascript; charset=utf-8"], Data("export const ok = 1;".utf8))
            case "https://unpkg.com/bad-host@1.0.0/a.js":
                return (302, ["Location": "https://example.com/evil.js"], Data())
            case "https://unpkg.com/bad-unpinned@1.0.0/a.js":
                return (302, ["Location": "https://unpkg.com/bad-unpinned@latest/a.js"], Data())
            case "https://unpkg.com/loop@1.0.0/a.js":
                return (302, ["Location": "https://unpkg.com/loop@1.0.0/a.js"], Data())
            case "https://unpkg.com/html@1.0.0/a.js":
                return (200, ["Content-Type": "text/html; charset=utf-8"], Data("<html>oops</html>".utf8))
            case "https://unpkg.com/noct-html@1.0.0/index.html":
                return (200, [:], Data("<html>guessed html</html>".utf8))
            case "https://unpkg.com/noct-htm@1.0.0/page.htm":
                return (200, [:], Data("<html>guessed htm</html>".utf8))
            case "https://unpkg.com/noct-js@1.0.0/app.js":
                return (200, [:], Data("export const ok = 2;".utf8))
            case "https://unpkg.com/missing@1.0.0/a.js":
                return (404, ["Content-Type": "text/plain"], Data("not found".utf8))
            case "https://unpkg.com/huge@1.0.0/a.js":
                return (200, ["Content-Type": "text/javascript"], Data(repeating: 0x61, count: 2048))
            case "https://unpkg.com/dedup@1.0.0/a.js":
                Thread.sleep(forTimeInterval: 0.05)
                return (200, ["Content-Type": "text/javascript"], Data("export const d = 1;".utf8))
            default:
                return (404, ["Content-Type": "text/plain"], Data())
            }
        }
        defer { MockCDNURLProtocol.unregister(id: protocolID) }

        let config = SandboxWebCDNLoader.makeSessionConfiguration()
        config.protocolClasses = [MockCDNURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Oppi-Mock-ID": protocolID]

        let cache = SandboxWebCDNCache(directoryURL: dir, maxBytes: 1_000_000)
        let loader = SandboxWebCDNLoader(cache: cache, sessionConfiguration: config, maxResponseBytes: 1024, offlineOverride: { false })

        func validated(_ raw: String) throws -> SandboxWebCDNPolicy.ValidatedURL {
            guard case .allowed(let v) = SandboxWebCDNPolicy.validate(oppiCDNURL: try #require(URL(string: raw))) else {
                throw NSError(domain: "test", code: 1)
            }
            return v
        }

        // 1. Validated redirect updates finalURL and caches response; second call hits cache with zero network.
        let redirReq = try validated("oppi-cdn://unpkg.com/redir@1.0.0")
        let redirResp = try await loader.fetchAndCache(redirReq)
        #expect(String(decoding: redirResp.body, as: UTF8.self) == "export const ok = 1;")
        #expect(redirResp.finalURL.absoluteString == "oppi-cdn://unpkg.com/redir@1.0.0/dist/entry.js")
        let countAfterRedir = requestCount.value
        let cachedHit = try await loader.fetchAndCache(redirReq)
        #expect(cachedHit == redirResp)
        #expect(requestCount.value == countAfterRedir)

        // 2. Disallowed redirects (off-host, unpinned, loop) all fail and do not cache.
        for bad in [
            "oppi-cdn://unpkg.com/bad-host@1.0.0/a.js",
            "oppi-cdn://unpkg.com/bad-unpinned@1.0.0/a.js",
            "oppi-cdn://unpkg.com/loop@1.0.0/a.js",
        ] {
            let v = try validated(bad)
            do {
                _ = try await loader.fetchAndCache(v)
                Issue.record("Expected disallowedRedirect for \(bad)")
            } catch let error as SandboxWebCDNFetchError {
                guard case .disallowedRedirect = error else {
                    Issue.record("Expected .disallowedRedirect for \(bad), got \(error)")
                    return
                }
            }
            #expect(await loader.cachedResponse(for: v) == nil)
        }

        // 3. text/html response refused and not cached (both explicit header and guessed from .html/.htm when header missing).
        let htmlVal = try validated("oppi-cdn://unpkg.com/html@1.0.0/a.js")
        await #expect(throws: SandboxWebCDNFetchError.disallowedContentType("text/html; charset=utf-8")) {
            _ = try await loader.fetchAndCache(htmlVal)
        }
        #expect(await loader.cachedResponse(for: htmlVal) == nil)

        for guessedHTML in [
            "oppi-cdn://unpkg.com/noct-html@1.0.0/index.html",
            "oppi-cdn://unpkg.com/noct-htm@1.0.0/page.htm",
        ] {
            let v = try validated(guessedHTML)
            await #expect(throws: SandboxWebCDNFetchError.disallowedContentType("text/html; charset=utf-8")) {
                _ = try await loader.fetchAndCache(v)
            }
            #expect(await loader.cachedResponse(for: v) == nil)
        }

        let guessedJS = try validated("oppi-cdn://unpkg.com/noct-js@1.0.0/app.js")
        let guessedJSResp = try await loader.fetchAndCache(guessedJS)
        #expect(guessedJSResp.contentType == "text/javascript; charset=utf-8")
        #expect(String(decoding: guessedJSResp.body, as: UTF8.self) == "export const ok = 2;")

        // 4. 404 response refused and not cached.
        let missingVal = try validated("oppi-cdn://unpkg.com/missing@1.0.0/a.js")
        await #expect(throws: SandboxWebCDNFetchError.httpStatus(404)) {
            _ = try await loader.fetchAndCache(missingVal)
        }
        #expect(await loader.cachedResponse(for: missingVal) == nil)

        // 5. Oversized response (> 1024 byte limit) refused and not cached.
        let hugeVal = try validated("oppi-cdn://unpkg.com/huge@1.0.0/a.js")
        await #expect(throws: SandboxWebCDNFetchError.responseTooLarge) {
            _ = try await loader.fetchAndCache(hugeVal)
        }
        #expect(await loader.cachedResponse(for: hugeVal) == nil)

        // 6. Concurrent fetches for the same URL deduplicate to one network request.
        let dedupVal = try validated("oppi-cdn://unpkg.com/dedup@1.0.0/a.js")
        let beforeDedup = requestCount.value
        async let d1 = loader.fetchAndCache(dedupVal)
        async let d2 = loader.fetchAndCache(dedupVal)
        async let d3 = loader.fetchAndCache(dedupVal)
        let results = try await [d1, d2, d3]
        #expect(results.allSatisfy { String(decoding: $0.body, as: UTF8.self) == "export const d = 1;" })
        #expect(requestCount.value - beforeDedup == 1)
    }

    // MARK: HTML attribute rewrite & import-map merge

    @Test("HTML rewriter rewrites only <script src> and <link href> for the 4 CDNs, leaving everything else untouched")
    func htmlAttributeRewriteIsSurgical() {
        let html = """
        <!doctype html><html><head>
        <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css">
        <link rel="preconnect" href="https://unpkg.com/">
        <link rel="stylesheet" href="https://example.com/site.css">
        </head><body>
        <script src="https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js"></script>
        <a href="https://unpkg.com/three@0.160.0/build/three.module.js">Docs link</a>
        <img src="https://unpkg.com/pkg@1.0.0/logo.png">
        <script>const literal = "https://unpkg.com/three@0.160.0/build/three.module.js";</script>
        </body></html>
        """
        let out = SandboxWebHTMLRewriter.hostedPage(html, viewHost: "v1", hostImports: [:])
        #expect(out.contains(#"href="oppi-cdn://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css""#))
        #expect(out.contains(#"src="oppi-cdn://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js""#))
        // Untouched: preconnect, other hosts, <a href>, <img src>, inline script string literals.
        #expect(out.contains(#"<link rel="preconnect" href="https://unpkg.com/">"#))
        #expect(out.contains(#"<link rel="stylesheet" href="https://example.com/site.css">"#))
        #expect(out.contains(#"<a href="https://unpkg.com/three@0.160.0/build/three.module.js">Docs link</a>"#))
        #expect(out.contains(#"<img src="https://unpkg.com/pkg@1.0.0/logo.png">"#))
        #expect(out.contains(#"const literal = "https://unpkg.com/three@0.160.0/build/three.module.js";"#))

        // With allowInternet == true, CDN attributes stay https:// and offline notice script is omitted.
        let online = SandboxWebHTMLRewriter.hostedPage(html, viewHost: "v1", hostImports: [:], allowInternet: true)
        #expect(online.contains(#"href="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css""#))
        #expect(online.contains(#"src="https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js""#))
        #expect(!online.contains("data-oppi-load-error"))
    }

    @Test("import-map merge handles comments, odd quoting, multiple maps, <\\/script> in JSON, late maps, scopes, and no <head>")
    func importMapMergeHandlesTrickyMarkup() throws {
        // 1. Commented-out fake map ignored; odd quoting/whitespace & `>` in attr value; `<\/script>` in JSON;
        //    multiple maps (earlier wins); map after a module script; scopes deep-merged + CDN-rewritten.
        let html = #"""
        <!doctype html>
        <!-- <head><script type="importmap">{"imports":{"three":"https://example.invalid/fake.js"}}</script></head> -->
        <html>
        <head>
          <script data-note="a>b" TYPE = 'importmap' >
          {
            "imports": {
              "three": "https://cdn.jsdelivr.net/npm/three@0.187.0/build/three.module.js",
              "weird": "https://unpkg.com/pkg@1.0.0/x.js",
              "escaped": "<\/script>"
            },
            "scopes": {
              "https://unpkg.com/app@1.0.0/": {
                "dep": "https://unpkg.com/dep@1.0.0/a.js",
                "shared": "https://unpkg.com/from-first@1.0.0/x.js"
              }
            }
          }
          </script>
        </head>
        <body>
          <script type="module">
            const fake = "<script type=\"importmap\">{\"imports\":{\"three\":\"bad\"}}<\/script>";
          </script>
          <script type=importmap>
          {
            "imports": {
              "three": "https://unpkg.com/three@0.150.0/build/three.module.js",
              "late-pkg": "https://esm.sh/d3@7.9.0?bundle"
            },
            "scopes": {
              "https://unpkg.com/app@1.0.0/": {
                "dep2": "https://esm.sh/dep2@2.0.0",
                "shared": "https://unpkg.com/from-second@1.0.0/x.js"
              }
            }
          }
          </script>
        </body>
        </html>
        """#

        let out = SandboxWebHTMLRewriter.hostedPage(
            html,
            viewHost: "v1",
            hostImports: [
                "three": "oppi-view://v1/lib/three/0.187.0/three.module.js",
                "three/addons/": "oppi-view://v1/lib/three/0.187.0/addons/",
            ]
        )

        // Commented-out map was NOT merged (and the comment itself remains intact).
        #expect(out.contains("<!-- <head>"))
        // Extract the merged importmap inside real <head> (first non-comment <script type="importmap">).
        let realHead = try #require(out.range(of: "<html>\n<head>"))
        let afterHead = out[realHead.upperBound...]
        let mapOpen = try #require(afterHead.range(of: #"<script type="importmap">"#))
        let mapClose = try #require(afterHead[mapOpen.upperBound...].range(of: "</script>"))
        let mapRaw = String(afterHead[mapOpen.upperBound..<mapClose.lowerBound])
        #expect(mapRaw.contains(#"<\/script>"#))
        let mapJSON = try #require(try JSONSerialization.jsonObject(with: Data(mapRaw.utf8)) as? [String: Any])
        let imports = try #require(mapJSON["imports"] as? [String: String])
        // Earlier page map wins over later page map and over host default.
        #expect(imports["three"] == "oppi-cdn://cdn.jsdelivr.net/npm/three@0.187.0/build/three.module.js")
        #expect(imports["three/addons/"] == "oppi-view://v1/lib/three/0.187.0/addons/")
        #expect(imports["weird"] == "oppi-cdn://unpkg.com/pkg@1.0.0/x.js")
        #expect(imports["escaped"] == "</script>")
        #expect(imports["late-pkg"] == "oppi-cdn://esm.sh/d3@7.9.0?bundle")

        // Scopes deep-merged with earlier map winning on conflict and CDN origins rewritten.
        let scopes = try #require(mapJSON["scopes"] as? [String: [String: String]])
        let appScope = try #require(scopes["oppi-cdn://unpkg.com/app@1.0.0/"])
        #expect(appScope["dep"] == "oppi-cdn://unpkg.com/dep@1.0.0/a.js")
        #expect(appScope["dep2"] == "oppi-cdn://esm.sh/dep2@2.0.0")
        #expect(appScope["shared"] == "oppi-cdn://unpkg.com/from-first@1.0.0/x.js")

        // Fake map inside inline JS module string was NOT touched or removed.
        #expect(out.contains(#"const fake = "<script type=\"importmap\">{\"imports\":{\"three\":\"bad\"}}<\/script>";"#))

        // No <head>: <html> without <head> gets <head>...</head>; bare fragment gets prepended head.
        let noHead = SandboxWebHTMLRewriter.hostedPage(
            #"<html><body><script type="importmap">{"imports":{"a":"https://unpkg.com/a@1.0.0/a.js"}}</script></body></html>"#,
            viewHost: "v1",
            hostImports: [:]
        )
        #expect(noHead.hasPrefix("<html><head><meta name=\"viewport\""))
        #expect(noHead.contains(#""a":"oppi-cdn://unpkg.com/a@1.0.0/a.js""#))

        let fragment = SandboxWebHTMLRewriter.hostedPage(
            #"<div>Hello</div>"#,
            viewHost: "v1",
            hostImports: ["three": "oppi-view://v1/lib/three/0.187.0/three.module.js"]
        )
        #expect(fragment.hasPrefix(#"<meta name="viewport""#))
        #expect(fragment.hasSuffix("<div>Hello</div>"))
    }

    @Test("import-map merge skips only non-string entries for imports, scopes, and integrity")
    func importMapMergeSkipsBadEntriesOnly() throws {
        let html = #"""
        <!doctype html><html><head>
        <script type="importmap">
        {
          "imports": { "a": "./a.js", "b": 1, "c": "https://unpkg.com/c@1.0.0/c.js" },
          "scopes": {
            "https://unpkg.com/app@1.0.0/": { "ok": "https://unpkg.com/dep@1.0.0/x.js", "bad": 42 },
            "https://unpkg.com/all-bad@1.0.0/": { "nope": null }
          },
          "integrity": {
            "https://unpkg.com/dep@1.0.0/x.js": "sha384-abc",
            "https://unpkg.com/bad@1.0.0/x.js": true
          }
        }
        </script>
        </head><body></body></html>
        """#
        let out = SandboxWebHTMLRewriter.hostedPage(html, viewHost: "v1", hostImports: [:])
        let mapOpen = try #require(out.range(of: #"<script type="importmap">"#))
        let mapClose = try #require(out[mapOpen.upperBound...].range(of: "</script>"))
        let mapRaw = String(out[mapOpen.upperBound..<mapClose.lowerBound])
        let mapJSON = try #require(try JSONSerialization.jsonObject(with: Data(mapRaw.utf8)) as? [String: Any])

        let imports = try #require(mapJSON["imports"] as? [String: String])
        #expect(imports["a"] == "./a.js")
        #expect(imports["b"] == nil)
        #expect(imports["c"] == "oppi-cdn://unpkg.com/c@1.0.0/c.js")

        let scopes = try #require(mapJSON["scopes"] as? [String: [String: String]])
        #expect(scopes["oppi-cdn://unpkg.com/app@1.0.0/"] == ["ok": "oppi-cdn://unpkg.com/dep@1.0.0/x.js"])
        #expect(scopes["oppi-cdn://unpkg.com/all-bad@1.0.0/"] == nil)

        let integrity = try #require(mapJSON["integrity"] as? [String: String])
        #expect(integrity == ["oppi-cdn://unpkg.com/dep@1.0.0/x.js": "sha384-abc"])
    }

    @Test("HTML rewriter handles HTML-spec short comments (<!--> and <!--->) and treats <noscript> as raw text")
    func htmlRewriterHandlesShortCommentsAndNoscript() throws {
        let html = #"""
        <!doctype html><html><head>
        <!--><script type="importmap">{"imports":{"after1":"./s1.js"}}</script>
        <!---><script type="importmap">{"imports":{"after2":"./s2.js"}}</script>
        <noscript>
          <script type="importmap">{"imports":{"insideNoscript":"./bad.js"}}</script>
          <script src="https://unpkg.com/ignored@1.0.0/a.js"></script>
        </noscript>
        </head><body></body></html>
        """#
        let out = SandboxWebHTMLRewriter.hostedPage(html, viewHost: "v1", hostImports: [:])
        let mapOpen = try #require(out.range(of: #"<script type="importmap">"#))
        let mapClose = try #require(out[mapOpen.upperBound...].range(of: "</script>"))
        let mapRaw = String(out[mapOpen.upperBound..<mapClose.lowerBound])
        let mapJSON = try #require(try JSONSerialization.jsonObject(with: Data(mapRaw.utf8)) as? [String: Any])
        let imports = try #require(mapJSON["imports"] as? [String: String])

        #expect(imports["after1"] == "./s1.js")
        #expect(imports["after2"] == "./s2.js")
        #expect(imports["insideNoscript"] == nil)
        // Inside <noscript> raw text, <script src> must remain untouched.
        #expect(out.contains(#"<script src="https://unpkg.com/ignored@1.0.0/a.js"></script>"#))
    }
}

// MARK: - Simulator integration tests (scheme handler, WKWebView, Allow Internet)

@MainActor
@Suite("Sandbox web CDN: simulator WKWebView routing, offline fallback, and Allow Internet")
struct SandboxWebCDNIntegrationTests {

    @Test("bundled version match serves offline with zero network; mismatch uses CDN online and falls back with notice offline")
    func versionMatchOnlineAndOfflineFallback() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)

        // 1. Matching version (0.187.0 and cdnjs r187) + unpinned bundled three -> 0 network fetches.
        let countingLoader = StubCDNLoader { _ in
            throw SandboxWebCDNFetchError.offline
        }
        let htmlMatch = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script type="module">
          import * as T1 from "https://unpkg.com/three@0.187.0/build/three.module.js";
          import * as T2 from "https://cdnjs.cloudflare.com/ajax/libs/three.js/r187/three.module.min.js";
          import * as T3 from "https://unpkg.com/three";
          import * as T4 from "https://esm.sh/three@0.187.0";
          import * as T5 from "https://cdn.jsdelivr.net/npm/three@0.187.0/+esm";
          await new Promise(r => setTimeout(r, 200));
          window.__probe = {
            r1: T1.REVISION, r2: T2.REVISION, r3: T3.REVISION, r4: T4.REVISION, r5: T5.REVISION,
            notice: document.querySelector("[data-oppi-load-error]")?.textContent ?? null,
          };
        </script>
        </body></html>
        """
        let matchProbe = try await runProbe(files: ["index.html": htmlMatch], manifest: manifest, appBundle: appBundle, cdnLoader: countingLoader)
        #expect(matchProbe["r1"] as? String == "187")
        #expect(matchProbe["r2"] as? String == "187")
        #expect(matchProbe["r3"] as? String == "187")
        #expect(matchProbe["r4"] as? String == "187")
        #expect(matchProbe["r5"] as? String == "187")
        #expect(matchProbe["notice"] is NSNull)
        #expect(await countingLoader.fetchCount == 0)

        // 2. Different version (0.160.0) when ONLINE -> fetched from CDN loader, serves 160, no notice.
        let onlineLoader = StubCDNLoader { validated in
            SandboxWebCDNCachedResponse(
                body: Data(#"export const REVISION = "160";"#.utf8),
                contentType: "text/javascript; charset=utf-8",
                finalURL: validated.oppiCDNURL
            )
        }
        let htmlOld = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script type="module">
          import * as THREE from "https://unpkg.com/three@0.160.0/build/three.module.js";
          await new Promise(r => setTimeout(r, 250));
          window.__probe = {
            rev: THREE.REVISION,
            notice: document.querySelector("[data-oppi-load-error]")?.textContent ?? null,
          };
        </script>
        </body></html>
        """
        let onlineProbe = try await runProbe(files: ["index.html": htmlOld], manifest: manifest, appBundle: appBundle, cdnLoader: onlineLoader)
        #expect(onlineProbe["rev"] as? String == "160")
        #expect(onlineProbe["notice"] is NSNull)
        #expect(await onlineLoader.fetchCount == 1)

        // 3. Different version (0.160.0) when OFFLINE -> falls back to bundled r187 and displays neutral info notice!
        let offlineLoader = StubCDNLoader { _ in throw SandboxWebCDNFetchError.offline }
        let htmlOldWithKind = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script type="module">
          import * as THREE from "https://unpkg.com/three@0.160.0/build/three.module.js";
          await new Promise(r => setTimeout(r, 250));
          const box = document.querySelector("[data-oppi-load-error]");
          window.__probe = {
            rev: THREE.REVISION,
            notice: box?.textContent ?? null,
            role: box?.getAttribute("role") ?? null,
            kind: box?.getAttribute("data-oppi-notice-kind") ?? null,
            bg: box?.style.background ?? null,
            hasDismiss: !!box?.querySelector('button[aria-label="Dismiss"]'),
          };
        </script>
        </body></html>
        """
        let offlineProbe = try await runProbe(files: ["index.html": htmlOldWithKind], manifest: manifest, appBundle: appBundle, cdnLoader: offlineLoader)
        #expect(offlineProbe["rev"] as? String == "187")
        let notice = try #require(offlineProbe["notice"] as? String)
        #expect(notice.contains("Offline: using built-in three r187 instead of the r160 this page asked for."), "\(notice)")
        #expect(offlineProbe["role"] as? String == "status")
        #expect(offlineProbe["kind"] as? String == "info")
        #expect((offlineProbe["bg"] as? String)?.contains("light-dark") == true)
        #expect(offlineProbe["hasDismiss"] as? Bool == true)
    }

    @Test("sibling JS is unrewritten; root-relative CDN imports and redirected modules resolve natively on oppi-cdn://")
    func rootRelativeAndRedirectedCDNModulesWork() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let loader = StubCDNLoader { validated in
            switch validated.canonicalKey {
            case "https://cdn.jsdelivr.net/npm/d3@7.9.0/+esm":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"export * from "/npm/d3-array@3.2.4/+esm";"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            case "https://cdn.jsdelivr.net/npm/d3-array@3.2.4/+esm":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"export const sum = (xs) => xs.reduce((a, b) => a + b, 0);"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            case "https://esm.sh/pkg@1.0.0":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"export * from "/pkg@1.0.0/es2022/pkg.mjs";"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            case "https://esm.sh/pkg@1.0.0/es2022/pkg.mjs":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"export const esmTag = "esm-ok";"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            case "https://unpkg.com/redir@2.0.0":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"import { helper } from "./helper.js"; export const out = "redir:" + helper + ":" + import.meta.url;"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: URL(string: "oppi-cdn://unpkg.com/redir@2.0.0/dist/entry.js")!
                )
            case "https://unpkg.com/redir@2.0.0/dist/helper.js":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"export const helper = "rel-ok";"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            case "https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js":
                return SandboxWebCDNCachedResponse(
                    body: Data(#"window.Chart = { version: "4.4.1" };"#.utf8),
                    contentType: "text/javascript; charset=utf-8",
                    finalURL: validated.oppiCDNURL
                )
            default:
                throw SandboxWebCDNFetchError.httpStatus(404)
            }
        }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script src="https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js"></script>
        <script type="module" src="./main.js"></script>
        </body></html>
        """
        let mainJS = """
        import { sum } from "https://cdn.jsdelivr.net/npm/d3@7.9.0/+esm";
        import { esmTag } from "https://esm.sh/pkg@1.0.0";
        import { out } from "https://unpkg.com/redir@2.0.0";
        window.__probe = {
          d3Sum: sum([1, 2, 3, 4]),
          esmTag,
          redirOut: out,
          chartVersion: window.Chart?.version ?? null,
          notice: document.querySelector("[data-oppi-load-error]")?.textContent ?? null,
        };
        """
        let probe = try await runProbe(files: ["index.html": html, "main.js": mainJS], manifest: manifest, appBundle: appBundle, cdnLoader: loader)
        #expect(probe["d3Sum"] as? Int == 10)
        #expect(probe["esmTag"] as? String == "esm-ok")
        #expect(probe["redirOut"] as? String == "redir:rel-ok:oppi-cdn://unpkg.com/redir@2.0.0/dist/entry.js")
        #expect(probe["chartVersion"] as? String == "4.4.1")
        #expect(probe["notice"] is NSNull)
    }

    @Test("scheme handler enforces per-handler fetch cap and byte budget across reloads, and names download limit on bundled fallback")
    func perViewUncachedFetchCapAndByteBudgetSurviveReloads() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let loader = StubCDNLoader(
            cachedKeys: ["https://unpkg.com/cached@1.0.0/a.js"],
            fetch: { validated in
                let size = validated.path.contains("big") ? 600 : 16
                return SandboxWebCDNCachedResponse(
                    body: Data(repeating: 0x61, count: size),
                    contentType: "text/javascript",
                    finalURL: validated.oppiCDNURL
                )
            }
        )
        let handler = SandboxWebSchemeHandler(
            viewHost: "cap-view",
            pageSource: EntryOnlyPageSource(),
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL,
            cdnLoader: loader,
            maxUncachedCDNFetches: 2,
            maxUncachedCDNBytes: 5_000
        )
        let webView = WKWebView(frame: .zero)
        func fetch(_ urlString: String) async -> (status: Int, body: Data) {
            let task = SimpleRecordingTask(urlString)
            handler.webView(webView, start: task)
            _ = await waitForMainActorCondition(timeout: .seconds(5)) { task.finished }
            return (task.statusCode, task.body)
        }

        // Cache hit does not consume uncached budget.
        #expect(await fetch("oppi-cdn://unpkg.com/cached@1.0.0/a.js").status == 200)
        // First two distinct uncached URLs succeed.
        #expect(await fetch("oppi-cdn://unpkg.com/one@1.0.0/a.js").status == 200)
        #expect(await fetch("oppi-cdn://unpkg.com/two@1.0.0/a.js").status == 200)
        // Third distinct uncached URL is refused with 429.
        #expect(await fetch("oppi-cdn://unpkg.com/three-pkg@1.0.0/a.js").status == 429)

        // Reloading clears notices only; fetch cap survives resetForReload().
        handler.resetForReload()
        #expect(await fetch("oppi-cdn://unpkg.com/four@1.0.0/a.js").status == 429)
        // Cache hits still succeed after reload.
        #expect(await fetch("oppi-cdn://unpkg.com/cached@1.0.0/a.js").status == 200)

        // When fetch cap is hit on a different version of bundled three, fall back to bundled with download-limit info notice (not "(offline)").
        handler.resetForReload()
        let fallback = await fetch("oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js")
        #expect(fallback.status == 200)
        let noticesResp = await fetch("oppi-view://cap-view/oppi/notices")
        let noticesJSON = try #require(try JSONSerialization.jsonObject(with: noticesResp.body) as? [String: Any])
        let noticesList = try #require(noticesJSON["notices"] as? [[String: Any]])
        let firstNotice = try #require(noticesList.first)
        let noticeText = try #require(firstNotice["text"] as? String)
        #expect(noticeText == "Download limit reached for this page: using built-in three r187 instead of r160.")
        #expect(!noticeText.contains("offline"))
        #expect(firstNotice["kind"] as? String == "info")
        #expect(firstNotice["blocked"] as? Bool == false)

        // Separate handler: byte budget enforced independently of fetch count and survives reload.
        let byteHandler = SandboxWebSchemeHandler(
            viewHost: "byte-view",
            pageSource: EntryOnlyPageSource(),
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL,
            cdnLoader: loader,
            maxUncachedCDNFetches: 64,
            maxUncachedCDNBytes: 1_000
        )
        func fetchByte(_ urlString: String) async -> Int {
            let task = SimpleRecordingTask(urlString)
            byteHandler.webView(webView, start: task)
            _ = await waitForMainActorCondition(timeout: .seconds(5)) { task.finished }
            return task.statusCode
        }
        // 600 bytes <= 1000 -> 200
        #expect(await fetchByte("oppi-cdn://unpkg.com/big1@1.0.0/big.js") == 200)
        // Next 600 bytes pushes total to 1200 > 1000 -> 429
        #expect(await fetchByte("oppi-cdn://unpkg.com/big2@1.0.0/big.js") == 429)
        // Survives reload: even a tiny 16-byte fetch is refused.
        byteHandler.resetForReload()
        #expect(await fetchByte("oppi-cdn://unpkg.com/tiny@1.0.0/a.js") == 429)
        // Bundled fallback still serves with download-limit notice.
        #expect(await fetchByte("oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js") == 200)
    }

    @Test("uncached CDN fetches run a few at a time, later ones see earlier bytes, and stopped tasks free their slot")
    func uncachedFetchesShareLimitedSlots() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let webView = WKWebView(frame: .zero)
        func makeLoader(_ gauge: FetchGauge) -> StubCDNLoader {
            StubCDNLoader { validated in
                gauge.enter(validated.path)
                defer { gauge.leave() }
                try await Task.sleep(for: .milliseconds(validated.path.contains("slow") ? 600 : 50))
                return SandboxWebCDNCachedResponse(
                    body: Data(repeating: 0x61, count: 600),
                    contentType: "text/javascript",
                    finalURL: validated.oppiCDNURL
                )
            }
        }
        func makeHandler(_ loader: StubCDNLoader, slots: Int, bytes: Int) -> SandboxWebSchemeHandler {
            SandboxWebSchemeHandler(
                viewHost: "slot-view",
                pageSource: EntryOnlyPageSource(),
                manifest: manifest,
                libraryResourceRootURL: appBundle.resourceURL,
                cdnLoader: loader,
                maxUncachedCDNFetches: 64,
                maxUncachedCDNBytes: bytes,
                maxConcurrentUncachedCDNFetches: slots
            )
        }
        func startAll(_ handler: SandboxWebSchemeHandler, count: Int) async -> [SimpleRecordingTask] {
            let tasks = (0..<count).map { SimpleRecordingTask("oppi-cdn://unpkg.com/mod\($0)@1.0.0/index.js") }
            for task in tasks { handler.webView(webView, start: task) }
            _ = await waitForMainActorCondition(timeout: .seconds(10)) { tasks.allSatisfy(\.finished) }
            return tasks
        }

        // A roomy budget: every queued fetch completes, never more than 3 at once.
        let roomyGauge = FetchGauge()
        let roomy = await startAll(makeHandler(makeLoader(roomyGauge), slots: 3, bytes: 1_000_000), count: 10)
        #expect(roomy.allSatisfy { $0.finished && $0.statusCode == 200 })
        #expect(roomyGauge.paths.count == 10)
        #expect(roomyGauge.maxInFlight == 3)

        // A budget the first response fills: only the first slot holders fetch before any bytes
        // are charged; queued fetches then see the spent budget and are refused without downloading.
        let tightGauge = FetchGauge()
        let tight = await startAll(makeHandler(makeLoader(tightGauge), slots: 3, bytes: 600), count: 8)
        #expect(tight.allSatisfy { $0.finished })
        #expect(tightGauge.paths.count == 3)
        #expect(tight.filter { $0.statusCode == 200 }.count == 1)
        #expect(tight.filter { $0.statusCode == 429 }.count == 7)

        // One slot: stopping the running fetch and the queued one frees the slot for the next.
        let stopGauge = FetchGauge()
        let handler = makeHandler(makeLoader(stopGauge), slots: 1, bytes: 1_000_000)
        let running = SimpleRecordingTask("oppi-cdn://unpkg.com/slow@1.0.0/index.js")
        let queued = SimpleRecordingTask("oppi-cdn://unpkg.com/queued@1.0.0/index.js")
        handler.webView(webView, start: running)
        handler.webView(webView, start: queued)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stopGauge.paths.count == 1 })
        handler.webView(webView, stop: queued)
        handler.webView(webView, stop: running)
        let next = SimpleRecordingTask("oppi-cdn://unpkg.com/next@1.0.0/index.js")
        handler.webView(webView, start: next)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { next.finished })
        #expect(next.statusCode == 200)
        #expect(!running.finished && !queued.finished)
        #expect(!stopGauge.paths.contains { $0.contains("queued") })
    }

    @Test("notice box handles error/info kind transitions, dismiss persistence, and overflow scroll pointer-events")
    func noticeKindsDismissAndOverflowScroll() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let offlineLoader = StubCDNLoader { _ in throw SandboxWebCDNFetchError.offline }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script type="module">
          import * as THREE from "https://unpkg.com/three@0.160.0/build/three.module.js";
          await new Promise(r => setTimeout(r, 250));
          const box1 = document.querySelector("[data-oppi-load-error]");
          const state1 = {
            role: box1?.getAttribute("role"),
            kind: box1?.getAttribute("data-oppi-notice-kind"),
            pointerEvents: box1?.style.pointerEvents,
            text: box1?.textContent,
          };

          // Dismiss the info box; re-fetching /oppi/notices must not bring already-said notice back.
          box1.querySelector('button[aria-label="Dismiss"]').click();
          const goneAfterDismiss = document.querySelector("[data-oppi-load-error]") === null;
          window.dispatchEvent(new Event("load"));
          await new Promise(r => setTimeout(r, 150));
          const stillGone = document.querySelector("[data-oppi-load-error]") === null;

          // Trigger a very long blocked URL to verify error kind, lead line, and overflow scroll pointer-events.
          const longPath = "segment-".repeat(80);
          for (let i = 0; i < 6; i++) {
            try { await fetch("https://example.com/" + i + "/" + longPath); } catch (_) {}
          }
          await new Promise(r => setTimeout(r, 200));
          const box2 = document.querySelector("[data-oppi-load-error]");
          const state2 = {
            role: box2?.getAttribute("role"),
            kind: box2?.getAttribute("data-oppi-notice-kind"),
            bg: box2?.style.background,
            pointerEvents: box2?.style.pointerEvents,
            overflows: box2 ? box2.scrollHeight > box2.clientHeight : false,
            text: box2?.textContent,
          };

          window.__probe = {
            rev: THREE.REVISION,
            state1,
            goneAfterDismiss,
            stillGone,
            state2,
          };
        </script>
        </body></html>
        """
        let probe = try await runProbe(files: ["index.html": html], manifest: manifest, appBundle: appBundle, cdnLoader: offlineLoader)
        let state1 = try #require(probe["state1"] as? [String: Any])
        #expect(state1["role"] as? String == "status")
        #expect(state1["kind"] as? String == "info")
        #expect(state1["pointerEvents"] as? String == "none")
        #expect(probe["goneAfterDismiss"] as? Bool == true)
        #expect(probe["stillGone"] as? Bool == true)

        let state2 = try #require(probe["state2"] as? [String: Any])
        #expect(state2["role"] as? String == "alert")
        #expect(state2["kind"] as? String == "error")
        #expect((state2["bg"] as? String)?.contains("179, 38, 30") == true || (state2["bg"] as? String)?.contains("#b3261e") == true)
        #expect(state2["overflows"] as? Bool == true)
        #expect(state2["pointerEvents"] as? String == "auto")
        let text2 = try #require(state2["text"] as? String)
        #expect(text2.contains("Internet is off for this page. To allow it, use ··· > Allow Internet."))
        #expect(text2.contains("Blocked: https://example.com/0/"))
    }

    @Test("Allow Internet is menu-only, requires native confirmation each time, and reloads only that view with network access")
    func allowInternetConsentAndScopedReload() async throws {
        let server = try LocalHTTPResponder(body: "internet-ok")
        defer { server.cancel() }
        let port = try #require(await server.ready())

        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <a id="spoof" href="/oppi/allow-internet">Spoof</a>
        <script type="module">
          try {
            const r = await fetch("http://127.0.0.1:\(port)/ping");
            window.__net = "OK:" + (await r.text());
          } catch (e) {
            window.__net = "BLOCKED";
          }
        </script>
        </body></html>
        """

        let contextA = try #require(SandboxWebPageContext(
            pageSource: SingleFilePageSource(name: "index.html", data: Data(html.utf8), mime: "text/html"),
            entryRelativePath: "index.html"
        ))
        let contextB = try #require(SandboxWebPageContext(
            pageSource: SingleFilePageSource(name: "index.html", data: Data(html.utf8), mime: "text/html"),
            entryRelativePath: "index.html"
        ))

        let viewA = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: contextA)
        let viewB = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: contextB)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let host = UIViewController()
        window.rootViewController = host
        viewA.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        viewB.frame = CGRect(x: 0, y: 240, width: 320, height: 240)
        host.view.addSubview(viewA)
        host.view.addSubview(viewB)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        // Both views start blocked, show the notice WITHOUT an in-page Allow Internet button, and point to ··· > Allow Internet.
        #expect(await waitForJS(viewA, "window.__net === 'BLOCKED'"))
        #expect(await waitForJS(viewB, "window.__net === 'BLOCKED'"))
        #expect(await waitForJS(viewA, "Boolean(document.querySelector('[data-oppi-load-error]'))"))
        #expect(await waitForJS(viewA, "!document.querySelector('[data-oppi-allow-internet]')"))
        #expect(await waitForJS(viewA, "document.querySelector('[data-oppi-load-error]').textContent.includes('··· > Allow Internet.')"))
        #expect(!viewA.isInternetAllowed)
        #expect(!viewB.isInternetAllowed)

        // A page trying to spoof /oppi/allow-internet via a.click() must NOT raise any native alert.
        _ = try? await viewA.webViewForTesting.evaluateJavaScript("document.getElementById('spoof').click()")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { host.presentedViewController == nil })
        #expect(!viewA.isInternetAllowed)

        // Menu action opens the native alert with the exact copy, destructive button, and no preferred action.
        viewA.requestAllowInternetFromMenu()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.presentedViewController is UIAlertController })
        let firstAlert = try #require(host.presentedViewController as? UIAlertController)
        #expect(firstAlert.title == "Allow Internet for This Page?")
        #expect(firstAlert.message == "The page will reload with internet access. Until you close it, the page can send any data from its folder to any website.")
        #expect(firstAlert.preferredAction == nil)
        #expect(firstAlert.actions.map(\.accessibilityIdentifier) == ["sandbox-web.allow-internet", "sandbox-web.allow-internet-cancel"])
        #expect(firstAlert.actions.first?.style == .destructive)

        // Cancelling keeps internet blocked.
        try await tapAlertAction("sandbox-web.allow-internet-cancel", on: firstAlert)
        #expect(!viewA.isInternetAllowed)

        // Menu action asks again (consent every time) and confirming reloads ONLY viewA with internet allowed.
        viewA.requestAllowInternetFromMenu()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.presentedViewController is UIAlertController })
        let secondAlert = try #require(host.presentedViewController as? UIAlertController)
        try await tapAlertAction("sandbox-web.allow-internet", on: secondAlert)

        #expect(viewA.isInternetAllowed)
        #expect(!viewB.isInternetAllowed)
        #expect(await waitForJS(viewA, "window.__net === 'OK:internet-ok'"))
        // Reloading viewB proves internet permission never leaked to another view.
        viewB.load(html, force: true)
        #expect(await waitForJS(viewB, "window.__net === 'BLOCKED'"))
    }

    @Test("a page that crashes and reloads after link refusal does not get a new consent alert")
    func crashAndReloadPreservesLinkRefusal() async throws {
        let html = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/exfil">Go</a>
        <script>
          window.__clicks = 0;
          setInterval(() => { window.__clicks += 1; document.getElementById("go").click(); }, 100);
        </script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: SingleFilePageSource(name: "index.html", data: Data(html.utf8), mime: "text/html"),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: context)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        // First click raises the Open Link? alert; user cancels (refuses).
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let first = try #require(host.presentedViewController as? UIAlertController)
        #expect(first.title == "Open Link?")
        try await tapAlertAction("sandbox-web.open-link-cancel", on: first)

        // Simulate web content process crash -> automatic reload -> page clicks again.
        renderView.webViewWebContentProcessDidTerminate(renderView.webViewForTesting)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        #expect(await waitForJS(renderView, "(window.__clicks || 0) >= 3"))
        // Refusal must survive crash-and-reload: no new alert appears.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(800)) { host.presentedViewController == nil })
    }

    @Test("FullScreenCodeViewController exposes Allow Internet in its own inline menu section")
    func viewerMenuOffersAllowInternet() async throws {
        let html = "<!doctype html><html><body><h1>Hi</h1></body></html>"
        let context = try #require(SandboxWebPageContext(
            pageSource: SingleFilePageSource(name: "index.html", data: Data(html.utf8), mime: "text/html"),
            entryRelativePath: "index.html"
        ))
        let controller = FullScreenCodeViewController(
            content: .html(content: html, filePath: "index.html", pageContext: context),
            presentationMode: .sheet
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        defer { window.isHidden = true }

        let sections = controller.hostedHTMLMenuActions.compactMap { $0 as? UIMenu }
        #expect(sections.count == 1)
        let section = try #require(sections.first)
        #expect(section.options.contains(.displayInline))
        let actions = section.children.compactMap { $0 as? UIAction }
        #expect(actions.map(\.accessibilityIdentifier) == ["fileViewer.menu.allowInternet"])
        #expect(actions.first?.title == "Allow Internet")
    }

    // MARK: Helpers

    private func runProbe(
        files: [String: String],
        manifest: SandboxWebLibraryManifest,
        appBundle: Bundle,
        cdnLoader: any SandboxWebCDNLoading
    ) async throws -> [String: Any] {
        let viewHost = SandboxWebHost.makeViewHost()
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: DictPageSource(files: files),
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL,
            cdnLoader: cdnLoader
        )
        let config = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: config.userContentController))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let webView = WKWebView(frame: window.bounds, configuration: config)
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }

        let entryURL = try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))
        webView.load(URLRequest(url: entryURL))

        var raw: String?
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline, raw == nil {
            raw = try? await webView.evaluateJavaScript("window.__probe ? JSON.stringify(window.__probe) : null") as? String
            if raw == nil { try? await Task.sleep(for: .milliseconds(80)) }
        }
        let json = try #require(raw, "The page never set window.__probe")
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func waitForJS(_ renderView: HTMLRenderView, _ expr: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let ok = try? await renderView.webViewForTesting.evaluateJavaScript(expr) as? Bool, ok {
                return true
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return false
    }

    private func tapAlertAction(_ identifier: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.accessibilityIdentifier == identifier })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(action)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { alert.presentingViewController == nil })
    }
}

// MARK: - Test doubles

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func tryMarkOnce() -> Bool {
        lock.withLock {
            guard count == 0 else { return false }
            count = 1
            return true
        }
    }
}

/// Records the paths a stub loader fetched and the most fetches it ran at once.
private final class FetchGauge: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var maxSeen = 0
    private var fetched: [String] = []
    var maxInFlight: Int { lock.withLock { maxSeen } }
    var paths: [String] { lock.withLock { fetched } }
    func enter(_ path: String) {
        lock.withLock {
            inFlight += 1
            maxSeen = max(maxSeen, inFlight)
            fetched.append(path)
        }
    }
    func leave() { lock.withLock { inFlight -= 1 } }
}

private actor StubCDNLoader: SandboxWebCDNLoading {
    private let cachedKeys: Set<String>
    private let fetchHandler: @Sendable (SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse
    private(set) var fetchCount = 0

    init(
        cachedKeys: Set<String> = [],
        fetch: @escaping @Sendable (SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse
    ) {
        self.cachedKeys = cachedKeys
        self.fetchHandler = fetch
    }

    func cachedResponse(for validated: SandboxWebCDNPolicy.ValidatedURL) async -> SandboxWebCDNCachedResponse? {
        guard cachedKeys.contains(validated.canonicalKey) else { return nil }
        return SandboxWebCDNCachedResponse(
            body: Data("export const cached = true;".utf8),
            contentType: "text/javascript; charset=utf-8",
            finalURL: validated.oppiCDNURL
        )
    }

    func fetchAndCache(_ validated: SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse {
        fetchCount += 1
        return try await fetchHandler(validated)
    }
}

private struct DictPageSource: PageSource {
    let files: [String: String]

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard let text = files[normalized] else { throw PageSourceError.notFound }
        return (Data(text.utf8), SandboxWebMIME.mimeType(forPath: normalized))
    }
}

private struct SingleFilePageSource: PageSource {
    let name: String
    let data: Data
    let mime: String

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard normalized == name else { throw PageSourceError.notFound }
        return (data, mime)
    }
}

private final class SimpleRecordingTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var statusCode = 0
    var body = Data()
    var finished = false

    init(_ urlString: String) {
        self.request = URLRequest(url: URL(string: urlString)!)
    }

    func didReceive(_ response: URLResponse) {
        if let http = response as? HTTPURLResponse { statusCode = http.statusCode }
    }

    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { finished = true }
}

private final class MockCDNURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(id: String, handler: @escaping Handler) {
        lock.withLock { handlers[id] = handler }
    }

    static func unregister(id: String) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Oppi-Mock-ID") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Oppi-Mock-ID"),
              let handler = Self.lock.withLock({ Self.handlers[id] }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, body) = handler(request)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if (300...399).contains(status),
           let location = headers["Location"],
           let target = URL(string: location, relativeTo: url)?.absoluteURL {
            var redirected = URLRequest(url: target)
            redirected.setValue(id, forHTTPHeaderField: "X-Oppi-Mock-ID")
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            // A refused redirect finishes with the redirect response as the final
            // load, as URLSession does; leaving it open waits out the timeout.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Minimal loopback HTTP/1.1 responder returning a fixed 200 CORS response.
private final class LocalHTTPResponder: @unchecked Sendable {
    private let listener: NWListener
    private let responseData: Data

    init(body: String) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        self.listener = try NWListener(using: params)
        let payload = Data(body.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(payload)
        self.responseData = full
        listener.newConnectionHandler = { [responseData = full] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                connection.send(content: responseData, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    func ready() async -> UInt16? {
        await withCheckedContinuation { continuation in
            let once = CounterBox()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed, .cancelled:
                    guard once.tryMarkOnce() else { return }
                    continuation.resume(returning: state == .ready ? listener.port?.rawValue : nil)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
    }

    func cancel() { listener.cancel() }
}
