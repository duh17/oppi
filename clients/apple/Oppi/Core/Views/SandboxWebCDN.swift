import Foundation

/// The CDN addresses agents write by habit for the libraries Oppi bundles
/// (`https://unpkg.com/three@0.160.0/build/three.module.js`,
/// `https://cdn.jsdelivr.net/npm/three@0.160.0/examples/jsm/controls/OrbitControls.js`),
/// served offline from the app bundle.
///
/// A hosted page never reaches a CDN: every response the scheme handler
/// serves from the page's folder has each known CDN origin rewritten to the
/// view's own `oppi-view://<id>/cdn/<host>/` route (`rewrite`), and the import
/// map sends a runtime-built address the same way. That route answers only
/// with a bundled library file (`libraryFile`), whatever version was asked
/// for, since one version of each library ships. Any other address stays
/// http(s), where CSP and the network blocker refuse it.
enum SandboxWebCDN {
    /// The CDN hosts whose addresses map to bundled files.
    static let hosts = ["unpkg.com", "cdn.jsdelivr.net", "esm.sh", "cdnjs.cloudflare.com"]

    /// cdnjs names a few packages its own way.
    private static let cdnjsPackages = ["three.js": "three"]

    /// `text` with every `http(s)://<cdn host>/` origin pointed at this view's `/cdn/<host>/` route.
    static func rewrite(_ text: String, viewHost: String) -> String {
        guard text.contains("://") else { return text }
        var rewritten = text
        for host in hosts {
            let target = routePrefix(host: host, viewHost: viewHost)
            for scheme in ["https", "http"] {
                rewritten = rewritten.replacingOccurrences(of: "\(scheme)://\(host)/", with: target)
            }
        }
        return rewritten
    }

    /// `oppi-view://<viewHost>/cdn/<host>/`.
    static func routePrefix(host: String, viewHost: String) -> String {
        "\(SandboxWebHost.viewScheme)://\(viewHost)/cdn/\(host)/"
    }

    /// The bundled file a CDN address names: its library and the path inside
    /// that library's folder. Nil for a package or file Oppi does not bundle.
    static func libraryFile(
        host: String,
        path: String,
        manifest: SandboxWebLibraryManifest
    ) -> (name: String, version: String, relativePath: String)? {
        guard let (package, subpath) = packageAndSubpath(host: host, path: path),
              let library = manifest.libraries.first(where: { $0.isWebRuntime && $0.name == package })
        else { return nil }
        let folder = "Libraries/\(library.name)/\(library.version)/"
        let candidates = bundledPaths(for: subpath, library: library)
        guard let relativePath = candidates.first(where: { candidate in
            library.files.contains { $0.path == folder + candidate }
        }) else { return nil }
        return (library.name, library.version, relativePath)
    }

    /// The npm package and the path inside it, with the version and any CDN
    /// decoration dropped.
    private static func packageAndSubpath(host: String, path: String) -> (String, String)? {
        var segments = path.split(separator: "/").map(String.init)
        switch host {
        case "cdn.jsdelivr.net":
            guard segments.first == "npm" else { return nil }
            segments.removeFirst()
        case "esm.sh":
            // esm.sh's build prefixes: /v135/three@…, /stable/three@…
            if let first = segments.first,
               first == "stable" || (first.hasPrefix("v") && Int(first.dropFirst()) != nil) {
                segments.removeFirst()
            }
        case "cdnjs.cloudflare.com":
            // /ajax/libs/three.js/r128/three.module.min.js
            guard segments.count >= 5, segments[0] == "ajax", segments[1] == "libs" else { return nil }
            return (cdnjsPackages[segments[2]] ?? segments[2], segments.dropFirst(4).joined(separator: "/"))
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
        // The version sits on the package's last segment: three@0.160.0, @scope/name@^1.2.
        if let last = nameSegments.last, let at = last.lastIndex(of: "@"), at != last.startIndex {
            nameSegments[nameSegments.count - 1] = String(last[..<at])
        }
        return (nameSegments.joined(separator: "/"), rest.joined(separator: "/"))
    }

    /// Where a published path lives in the bundled folder, most exact first.
    private static func bundledPaths(
        for subpath: String,
        library: SandboxWebLibraryManifest.Library
    ) -> [String] {
        var path = subpath
        // jsDelivr's ES-module wrapper: /npm/three@x/+esm, …/OrbitControls.js/+esm
        if path == "+esm" { path = "" }
        if path.hasSuffix("/+esm") { path.removeLast("/+esm".count) }
        if path.isEmpty {
            // The package's own entry: its bare import-map target.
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
