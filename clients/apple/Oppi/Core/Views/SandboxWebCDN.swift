import Foundation

/// CDN routing, version matching, and fetch policy for hosted HTML pages.
///
/// Hosted pages never talk to the network directly: module imports from the four
/// allowlisted CDNs map through the import map to `oppi-cdn://<cdn-host>/...`,
/// and HTML `<script src>` / `<link href>` attributes pointing at those four
/// origins rewrite to the same `oppi-cdn://` scheme. Giving each CDN its own
/// custom-scheme origin lets root-relative imports inside CDN bundles (such as
/// esm.sh `/three@0.160.0/es2022/three.mjs` and jsDelivr `/npm/d3-array@3.2.4/+esm`)
/// resolve to the same CDN naturally without rewriting JS or CSS files.
enum SandboxWebCDN {
    /// The four allowlisted CDN hosts.
    static let hosts = ["unpkg.com", "cdn.jsdelivr.net", "esm.sh", "cdnjs.cloudflare.com"]
    static let hostSet: Set<String> = Set(hosts)

    /// cdnjs names a few packages its own way.
    private static let cdnjsPackages = ["three.js": "three"]

    /// `oppi-cdn://<host>/`.
    static func routePrefix(host: String) -> String {
        "\(SandboxWebHost.cdnScheme)://\(host.lowercased())/"
    }

    /// Rewrites a single URL string whose origin is one of the four allowlisted
    /// CDN hosts (`http://` or `https://`) to `oppi-cdn://<host>/...`.
    /// Returns `url` unchanged for any other origin or relative path.
    static func rewriteCDNOriginPrefix(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else { return url }
        let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
        guard scheme == "https" || scheme == "http" else { return url }
        let afterScheme = trimmed[schemeRange.upperBound...]
        guard let slash = afterScheme.firstIndex(of: "/") else { return url }
        let host = afterScheme[..<slash].lowercased()
        guard hostSet.contains(host) else { return url }
        let pathAndRest = afterScheme[slash...]
        return "\(SandboxWebHost.cdnScheme)://\(host)\(pathAndRest)"
    }

    /// Parsed library reference for a CDN path, used for bundled-library lookup
    /// and version comparison.
    struct BundledMatch: Equatable, Sendable {
        let name: String
        let bundledVersion: String
        let requestedVersion: String?
        let relativePath: String

        /// True when the requested version matches the bundled library's version
        /// (or no specific version was requested).
        var matchesBundledVersion: Bool {
            guard let requestedVersion else { return true }
            return SandboxWebCDN.versionsMatch(
                requested: requestedVersion,
                bundled: bundledVersion,
                libraryName: name
            )
        }
    }

    /// The bundled file a CDN address names, if Oppi bundles that library and
    /// file. Returns nil for packages or files Oppi does not bundle.
    static func libraryFile(
        host: String,
        path: String,
        manifest: SandboxWebLibraryManifest
    ) -> BundledMatch? {
        guard let parsed = parsePackageReference(host: host.lowercased(), path: path),
              let library = manifest.libraries.first(where: { $0.isWebRuntime && $0.name == parsed.package })
        else { return nil }
        let folder = "Libraries/\(library.name)/\(library.version)/"
        let candidates = bundledPaths(for: parsed.subpath, library: library)
        guard let relativePath = candidates.first(where: { candidate in
            library.files.contains { $0.path == folder + candidate }
        }) else { return nil }
        return BundledMatch(
            name: library.name,
            bundledVersion: library.version,
            requestedVersion: parsed.version,
            relativePath: relativePath
        )
    }

    /// Whether a requested CDN version equals a bundled library version.
    ///
    /// Exact string equality always matches. For `three`, cdnjs revision tags
    /// like `r187` match bundled `0.187.x`.
    static func versionsMatch(requested: String, bundled: String, libraryName: String) -> Bool {
        if requested == bundled { return true }
        if libraryName == "three" {
            if let reqRev = threeRevisionNumber(from: requested),
               let bunRev = threeRevisionNumber(from: bundled) {
                // `r187` matches `0.187.x`; two full semvers must match patch too (checked above).
                let requestedIsShortRev = requested.hasPrefix("r") || requested.hasPrefix("R")
                let bundledIsShortRev = bundled.hasPrefix("r") || bundled.hasPrefix("R")
                if requestedIsShortRev || bundledIsShortRev {
                    return reqRev == bunRev
                }
            }
        }
        return false
    }

    /// Formats the on-page fallback notice shown when a requested version of a
    /// bundled library could not be fetched offline and Oppi fell back to the
    /// bundled copy.
    static func offlineFallbackNotice(
        libraryName: String,
        requestedVersion: String,
        bundledVersion: String
    ) -> String {
        let reqLabel = displayVersion(requestedVersion, libraryName: libraryName)
        let bunLabel = displayVersion(bundledVersion, libraryName: libraryName)
        return "Offline: using built-in \(libraryName) \(bunLabel) instead of the \(reqLabel) this page asked for."
    }

    /// Formats the on-page fallback notice shown when the per-page CDN fetch or
    /// byte budget was reached and Oppi fell back to the bundled copy.
    static func downloadLimitFallbackNotice(
        libraryName: String,
        requestedVersion: String,
        bundledVersion: String
    ) -> String {
        let reqLabel = displayVersion(requestedVersion, libraryName: libraryName)
        let bunLabel = displayVersion(bundledVersion, libraryName: libraryName)
        return "Download limit reached for this page: using built-in \(libraryName) \(bunLabel) instead of \(reqLabel)."
    }

    private static func displayVersion(_ version: String, libraryName: String) -> String {
        if libraryName == "three", let rev = threeRevisionNumber(from: version) {
            if version.hasPrefix("r") || version.hasPrefix("R") {
                return "r\(rev)"
            }
            if version == "0.\(rev).0" {
                return "r\(rev)"
            }
        }
        return version
    }

    /// Parses `r187` or `0.187.0` -> `187`.
    static func threeRevisionNumber(from version: String) -> Int? {
        if version.hasPrefix("r") || version.hasPrefix("R") {
            let digits = version.dropFirst()
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
            return Int(digits)
        }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0] == "0",
              let minor = Int(parts[1]),
              parts[1].allSatisfy(\.isNumber)
        else { return nil }
        return minor
    }

    /// Parsed package name, optional raw version string, and subpath inside the package.
    struct PackageReference: Equatable, Sendable {
        let package: String
        let version: String?
        let subpath: String
    }

    /// Extracts `(package, version, subpath)` for any of the four CDN hosts.
    static func parsePackageReference(host: String, path: String) -> PackageReference? {
        let trimmedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var segments = trimmedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty }) else { return nil }

        switch host {
        case "cdn.jsdelivr.net":
            guard segments.first == "npm" else { return nil }
            segments.removeFirst()
        case "esm.sh":
            // esm.sh build prefixes: /v135/three@..., /stable/three@...
            if let first = segments.first,
               first == "stable" || (first.hasPrefix("v") && first.count > 1 && first.dropFirst().allSatisfy(\.isNumber)) {
                segments.removeFirst()
            }
        case "cdnjs.cloudflare.com":
            // /ajax/libs/three.js/0.187.0/three.module.min.js or /ajax/libs/three.js/r128/three.min.js
            guard segments.count >= 5, segments[0] == "ajax", segments[1] == "libs" else { return nil }
            let rawName = segments[2]
            let version = segments[3]
            let subpath = segments.dropFirst(4).joined(separator: "/")
            return PackageReference(
                package: cdnjsPackages[rawName] ?? rawName,
                version: version,
                subpath: subpath
            )
        case "unpkg.com":
            break
        default:
            return nil
        }

        guard let first = segments.first else { return nil }
        var nameSegments: [String]
        if first.hasPrefix("@") {
            guard segments.count >= 2 else { return nil }
            nameSegments = [first, segments[1]]
        } else {
            nameSegments = [first]
        }
        let rest = segments.dropFirst(nameSegments.count)
        var version: String?
        if let last = nameSegments.last, let at = last.lastIndex(of: "@"), at != last.startIndex {
            version = String(last[last.index(after: at)...])
            nameSegments[nameSegments.count - 1] = String(last[..<at])
        }
        let packageName = nameSegments.joined(separator: "/")
        guard !packageName.isEmpty else { return nil }
        return PackageReference(package: packageName, version: version, subpath: rest.joined(separator: "/"))
    }

    /// Where a published path lives in the bundled folder, most exact first.
    private static func bundledPaths(
        for subpath: String,
        library: SandboxWebLibraryManifest.Library
    ) -> [String] {
        var path = subpath
        // jsDelivr's ES-module wrapper: /npm/three@x/+esm, .../OrbitControls.js/+esm
        if path == "+esm" { path = "" }
        if path.hasSuffix("/+esm") { path.removeLast("/+esm".count) }
        if path.isEmpty {
            return library.importMap[library.name].map { [$0.hasPrefix("/") ? String($0.dropFirst()) : $0] } ?? []
        }
        if path.hasPrefix("build/") { path.removeFirst("build/".count) }
        if path.hasPrefix("examples/jsm/") { path = "addons/" + path.dropFirst("examples/jsm/".count) }
        var paths = [path]
        // The bundled files are minified already, under their unminified names.
        if path.hasSuffix(".min.js") { paths.append(String(path.dropLast(".min.js".count)) + ".js") }
        if !path.hasSuffix(".js") { paths.append(path + ".js") }
        return paths
    }
}

/// Enforces the native CDN fetch rule for hosted HTML pages.
///
/// Every outbound CDN request and every redirect hop must pass `validate`:
/// - `https` GET only, to the four allowlisted CDN hosts, with no userinfo or custom port.
/// - Version-pinned only: npm `name@x.y.z` (prerelease allowed; no ranges/tags/partial versions),
///   or cdnjs `/ajax/libs/<name>/<version>/...` with a concrete version.
/// - Strict path charset (`[A-Za-z0-9._@+-]`), segment count, segment length, and total path
///   length caps so a page cannot tunnel arbitrary data in a CDN path.
/// - No fragments, and no query strings except a small justified allowlist on `esm.sh`.
enum SandboxWebCDNPolicy {
    static let maxPathLength = 256
    static let maxPathSegments = 16
    static let maxSegmentLength = 80
    static let maxQueryLength = 96
    static let maxQueryItems = 4
    static let maxUncachedFetchesPerView = 64
    static let maxUncachedBytesPerView = 50 * 1024 * 1024
    /// Uncached fetches one view runs at once; the rest wait their turn. The byte budget is
    /// charged when a fetch finishes, so this bounds its overshoot to this many responses.
    static let maxConcurrentUncachedFetchesPerView = 4
    static let maxResponseBytes = 10 * 1024 * 1024
    static let maxRedirects = 5
    static let requestTimeout: TimeInterval = 15
    static let resourceTimeout: TimeInterval = 30

    /// The minimal `esm.sh` query keys allowed for module resolution:
    /// - `target`: ES build target esm.sh emits on internal imports (e.g. `es2022`, `esnext`).
    /// - `bundle`: flag (`?bundle` or `?bundle=true`) asking esm.sh to inline sub-dependencies so
    ///   pinned entrypoints do not emit unpinned dependency imports.
    /// - `external`: comma-separated package names kept external (e.g. `three`).
    /// - `deps`: comma-separated pinned dependency overrides (e.g. `react@18.3.1`).
    ///
    /// All other query keys on `esm.sh`, and any query string on the other three CDNs, are refused.
    static let esmShAllowedQueryKeys: Set<String> = ["target", "bundle", "external", "deps"]

    /// A validated, pinned CDN URL ready for cache lookup or native HTTPS fetch.
    struct ValidatedURL: Equatable, Sendable {
        let host: String
        /// Leading-slash path (e.g. `/three@0.160.0/build/three.module.js`).
        let path: String
        /// Canonical sorted query string (without `?`), or nil.
        let canonicalQuery: String?
        let packageName: String
        let version: String
        let subpath: String

        let httpsURL: URL

        let oppiCDNURL: URL

        /// Canonical cache key (`https://<host><path>[?<canonicalQuery>]`).
        var canonicalKey: String { httpsURL.absoluteString }
    }

    enum ValidationResult: Equatable, Sendable {
        case allowed(ValidatedURL)
        /// Valid host and safe path structure, but the version is missing or unpinned.
        /// May fall back to a bundled library if it names one; never fetched from network.
        case unpinned(host: String, path: String, reason: String)
        /// Refused outright (wrong host/scheme, disallowed query/fragment, unsafe path, too long).
        case refused(reason: String)
    }

    /// Validates an incoming `oppi-cdn://<host>/...` request from WebKit.
    static func validate(oppiCDNURL url: URL) -> ValidationResult {
        guard url.scheme?.lowercased() == SandboxWebHost.cdnScheme else {
            return .refused(reason: "Scheme must be \(SandboxWebHost.cdnScheme)")
        }
        return validateComponents(url: url, requireHTTPS: false)
    }

    /// Validates an `https://` URL (including redirect targets).
    static func validate(httpsURL url: URL) -> ValidationResult {
        guard url.scheme?.lowercased() == "https" else {
            return .refused(reason: "CDN fetches require https")
        }
        return validateComponents(url: url, requireHTTPS: true)
    }

    private static func validateComponents(url: URL, requireHTTPS: Bool) -> ValidationResult {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return .refused(reason: "Malformed URL")
        }
        if components.user != nil || components.password != nil {
            return .refused(reason: "User info is not allowed")
        }
        if let port = components.port {
            if !(requireHTTPS && port == 443) {
                return .refused(reason: "Non-default port is not allowed")
            }
        }
        if components.fragment != nil {
            return .refused(reason: "URL fragments are not allowed")
        }
        guard let rawHost = components.host?.lowercased(), SandboxWebCDN.hostSet.contains(rawHost) else {
            return .refused(reason: "Host is not an allowlisted CDN")
        }

        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/"), rawPath.count > 1 else {
            return .refused(reason: "Missing CDN path")
        }
        guard rawPath.count <= maxPathLength else {
            return .refused(reason: "CDN path exceeds \(maxPathLength) characters")
        }
        // Disallow any percent encoding, backslashes, control chars, or whitespace.
        if rawPath.contains("%") || rawPath.contains("\\") {
            return .refused(reason: "Percent-encoding and backslashes are not allowed in CDN paths")
        }

        let segments = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count <= maxPathSegments else {
            return .refused(reason: "CDN path exceeds \(maxPathSegments) segments")
        }
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != ".." else {
                return .refused(reason: "Empty or dot path segment is not allowed")
            }
            guard segment.count <= maxSegmentLength else {
                return .refused(reason: "CDN path segment exceeds \(maxSegmentLength) characters")
            }
            guard isAllowedPathSegment(segment) else {
                // Distinguish range syntax (`^`, `~`, `*`) in a package version from arbitrary junk
                // so callers get a clear unpinned/refused reason, while still never allowing fetch.
                return .refused(reason: "Disallowed character in CDN path segment")
            }
        }

        let canonicalQuery: String?
        if let rawQuery = components.percentEncodedQuery, !rawQuery.isEmpty {
            switch validateQuery(rawQuery, host: rawHost) {
            case .success(let normalized):
                canonicalQuery = normalized
            case .failure(let reason):
                return .refused(reason: reason.message)
            }
        } else {
            canonicalQuery = nil
        }

        let pathWithoutLeadingSlash = String(rawPath.dropFirst())
        guard let ref = SandboxWebCDN.parsePackageReference(host: rawHost, path: pathWithoutLeadingSlash) else {
            return .refused(reason: "Unrecognized CDN package path for \(rawHost)")
        }
        guard isValidPackageName(ref.package, host: rawHost) else {
            return .refused(reason: "Invalid package name")
        }

        guard let version = ref.version, !version.isEmpty else {
            return .unpinned(host: rawHost, path: pathWithoutLeadingSlash, reason: "CDN URL must pin an exact version")
        }

        let isPinned: Bool = if rawHost == "cdnjs.cloudflare.com" {
            isPinnedCDNJSVersion(version)
        } else {
            isPinnedSemver(version)
        }
        guard isPinned else {
            return .unpinned(
                host: rawHost,
                path: pathWithoutLeadingSlash,
                reason: "CDN version '\(version)' is not pinned (use exact x.y.z)"
            )
        }

        var httpsComponents = URLComponents()
        httpsComponents.scheme = "https"
        httpsComponents.host = rawHost
        httpsComponents.path = rawPath
        httpsComponents.query = canonicalQuery
        var cdnComponents = httpsComponents
        cdnComponents.scheme = SandboxWebHost.cdnScheme
        guard let httpsURL = httpsComponents.url, let oppiCDNURL = cdnComponents.url else {
            return .refused(reason: "Could not build canonical CDN URL")
        }

        return .allowed(ValidatedURL(
            host: rawHost,
            path: rawPath,
            canonicalQuery: canonicalQuery,
            packageName: ref.package,
            version: version,
            subpath: ref.subpath,
            httpsURL: httpsURL,
            oppiCDNURL: oppiCDNURL
        ))
    }

    private struct QueryError: Error { let message: String }

    private static func validateQuery(_ rawQuery: String, host: String) -> Result<String, QueryError> {
        guard host == "esm.sh" else {
            return .failure(QueryError(message: "Query strings are not allowed on \(host)"))
        }
        guard rawQuery.count <= maxQueryLength else {
            return .failure(QueryError(message: "Query string exceeds \(maxQueryLength) characters"))
        }
        guard !rawQuery.contains("%") else {
            return .failure(QueryError(message: "Percent-encoding is not allowed in CDN query"))
        }
        let pairs = rawQuery.split(separator: "&", omittingEmptySubsequences: false)
        guard !pairs.isEmpty, pairs.count <= maxQueryItems else {
            return .failure(QueryError(message: "Too many query parameters"))
        }
        var seen: Set<String> = []
        var normalized: [(String, String?)] = []
        for pair in pairs {
            guard !pair.isEmpty else {
                return .failure(QueryError(message: "Empty query parameter"))
            }
            let key: String
            let value: String?
            if let eq = pair.firstIndex(of: "=") {
                key = String(pair[..<eq])
                value = String(pair[pair.index(after: eq)...])
            } else {
                key = String(pair)
                value = nil
            }
            guard esmShAllowedQueryKeys.contains(key) else {
                return .failure(QueryError(message: "Disallowed esm.sh query key '\(key)'"))
            }
            guard seen.insert(key).inserted else {
                return .failure(QueryError(message: "Duplicate query key '\(key)'"))
            }
            guard isValidEsmShQueryValue(key: key, value: value) else {
                return .failure(QueryError(message: "Invalid value for esm.sh query key '\(key)'"))
            }
            normalized.append((key, value))
        }
        normalized.sort { $0.0 < $1.0 }
        let rendered = normalized.map { key, value in
            if let value { return "\(key)=\(value)" }
            return key
        }.joined(separator: "&")
        return .success(rendered)
    }

    private static func isValidEsmShQueryValue(key: String, value: String?) -> Bool {
        switch key {
        case "bundle":
            guard let value else { return true }
            return value == "true" || value == "1"
        case "target":
            guard let value, (2...12).contains(value.count) else { return false }
            return value.unicodeScalars.allSatisfy { scalar in
                (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
            }
        case "external":
            guard let value, (1...64).contains(value.count) else { return false }
            let items = value.split(separator: ",", omittingEmptySubsequences: false)
            guard !items.isEmpty else { return false }
            return items.allSatisfy { item in
                isValidPackageName(String(item), host: "esm.sh")
            }
        case "deps":
            guard let value, (1...64).contains(value.count) else { return false }
            let items = value.split(separator: ",", omittingEmptySubsequences: false)
            guard !items.isEmpty else { return false }
            return items.allSatisfy { item in
                guard !item.isEmpty,
                      let at = item.lastIndex(of: "@"),
                      at != item.startIndex
                else { return false }
                let pkg = String(item[..<at])
                let ver = String(item[item.index(after: at)...])
                return isValidPackageName(pkg, host: "esm.sh") && isPinnedSemver(ver)
            }
        default:
            return false
        }
    }

    /// Strict ASCII charset for CDN path segments: `[A-Za-z0-9._@+-]`.
    private static func isAllowedPathSegment(_ segment: String) -> Bool {
        segment.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == "@"
                || scalar == "+" || scalar == "-"
        }
    }

    private static func isValidPackageName(_ name: String, host: String) -> Bool {
        guard !name.isEmpty, name.count <= 80 else { return false }
        if host == "cdnjs.cloudflare.com" {
            return name.unicodeScalars.allSatisfy { scalar in
                (scalar >= "A" && scalar <= "Z")
                    || (scalar >= "a" && scalar <= "z")
                    || (scalar >= "0" && scalar <= "9")
                    || scalar == "." || scalar == "_" || scalar == "-"
            }
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard parts[0].hasPrefix("@"), parts[0].count > 1, !parts[1].isEmpty else { return false }
            return isValidNpmNamePart(parts[0].dropFirst()) && isValidNpmNamePart(parts[1])
        }
        guard parts.count == 1 else { return false }
        return isValidNpmNamePart(parts[0][...])
    }

    private static func isValidNpmNamePart(_ part: Substring) -> Bool {
        guard !part.isEmpty, !part.hasPrefix("."), !part.hasPrefix("_"), !part.contains("..") else { return false }
        return part.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    /// Exact pinned npm semver: `x.y.z` or `x.y.z-prerelease.1` (no ranges, tags, wildcards, or partial versions).
    static func isPinnedSemver(_ version: String) -> Bool {
        guard version.count <= 48 else { return false }
        let mainAndPre = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = mainAndPre[0]
        let coreParts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count == 3 else { return false }
        for part in coreParts {
            guard !part.isEmpty, part.count <= 5, part.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                return false
            }
            if part.count > 1 && part.first == "0" { return false }
        }
        if mainAndPre.count == 2 {
            let prerelease = mainAndPre[1]
            guard !prerelease.isEmpty else { return false }
            let identifiers = prerelease.split(separator: ".", omittingEmptySubsequences: false)
            for id in identifiers {
                guard !id.isEmpty else { return false }
                guard id.unicodeScalars.allSatisfy({ scalar in
                    (scalar >= "A" && scalar <= "Z")
                        || (scalar >= "a" && scalar <= "z")
                        || (scalar >= "0" && scalar <= "9")
                        || scalar == "-"
                }) else { return false }
            }
        }
        return true
    }

    /// Concrete cdnjs version: either exact semver `x.y.z(-prerelease)?` or legacy three.js `r<digits>`.
    static func isPinnedCDNJSVersion(_ version: String) -> Bool {
        if isPinnedSemver(version) { return true }
        if version.hasPrefix("r"), version.count >= 2, version.count <= 6 {
            let digits = version.dropFirst()
            return digits.unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "9" }
        }
        return false
    }

    /// Refuses HTML responses so a CDN error page or HTML payload can never execute or cache.
    static func isAllowedResponseContentType(_ contentType: String?) -> Bool {
        guard let contentType, !contentType.isEmpty else { return true }
        let mime = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return mime != "text/html" && mime != "application/xhtml+xml"
    }
}
