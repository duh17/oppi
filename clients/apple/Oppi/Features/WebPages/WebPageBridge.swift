import Foundation
import WebKit

/// A web origin (scheme, host, port): what a server's page may load, and who may speak for it.
struct WebOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    /// Nil for anything but http and https with a host. A port of 0 is the scheme's own, as WebKit says it.
    init?(scheme: String?, host: String?, port: Int?) {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port.flatMap { $0 == 0 ? nil : $0 } ?? (scheme == "https" ? 443 : 80)
    }

    init?(_ url: URL?) {
        self.init(scheme: url?.scheme, host: url?.host(percentEncoded: false), port: url?.port)
    }

    @MainActor
    init?(_ origin: WKSecurityOrigin) {
        self.init(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    /// The page a server's answer to `POST /web-pages/open` names: a path on this origin, else nil.
    func page(at path: String) -> URL? {
        guard path.hasPrefix("/"), var base = URLComponents(string: "\(scheme)://localhost:\(port)") else { return nil }
        base.host = host.contains(":") ? "[\(host)]" : host
        let url = URL(string: path, relativeTo: base.url)?.absoluteURL
        return Self(url) == self ? url : nil
    }

    /// Whether the paired server's certificate rule answers a challenge from `space`; every other
    /// host gets the system's own check.
    func covers(_ space: URLProtectionSpace) -> Bool {
        scheme == "https" && Self(scheme: scheme, host: space.host, port: space.port) == self
    }

    /// Where a navigation of the page's main frame goes.
    enum Navigation: Equatable { case load, askToOpen(URL), refuse }

    /// The page stays on its origin. A link to another web address may open outside it, once the
    /// person confirms (`WebLinkConfirm`): `isLink` is no proof of a tap. No other scheme leaves.
    func navigation(to url: URL?, isLink: Bool) -> Navigation {
        if Self(url) == self { return .load }
        guard isLink, let url, Self(url) != nil else { return .refuse }
        return .askToOpen(url)
    }
}

/// The app's side of host bridge v1, which a page may speak: WebKit's message handler `piHost`
/// from the page, the window event `pi-host` to it. Only `hello`, `values`, `ready`, `bye`,
/// `route` and `signedOut` are read; any other message, version, or shape is ignored.
struct WebPageBridge {
    static let handler = "piHost"
    /// Dispatches the argument `message` on the page's window.
    static let dispatch = "window.dispatchEvent(new CustomEvent('pi-host', { detail: message }))"

    enum Message: Equatable {
        case hello
        case ready(Int)
        case bye
        case route(String)
        case signedOut(Int)
    }

    /// The number of the last values sent: grows, never restarts.
    private var sequence = 0
    private var lastHello: Int?
    /// Where the page last said it is, for a new link to come back to.
    var route: String?

    /// Asks the page for `ready` with these values.
    mutating func hello(insets: UIEdgeInsets) -> [String: Any] {
        var message = numbered("hello", insets)
        message["capabilities"] = ["route", "signIn"]
        lastHello = sequence
        return message
    }

    /// The values changed. Nil before the first `hello`, which brings them.
    mutating func values(insets: UIEdgeInsets) -> [String: Any]? {
        lastHello == nil ? nil : numbered("values", insets)
    }

    /// Whether a `ready` or `signedOut` with this number answers the latest `hello`.
    func answersHello(_ number: Int) -> Bool {
        lastHello.map { number >= $0 } ?? false
    }

    /// The navigation bar is the app's own, above the page: no titlebar area, no regions.
    private mutating func numbered(_ kind: String, _ insets: UIEdgeInsets) -> [String: Any] {
        sequence += 1
        return [
            "kind": kind,
            "version": 1,
            "sequence": sequence,
            "values": [
                "insets": ["top": insets.top, "right": insets.right, "bottom": insets.bottom, "left": insets.left],
                "titlebarArea": ["x": 0, "y": 0, "width": 0, "height": 0],
                "regions": [Any](),
            ] as [String: Any],
        ]
    }

    // MARK: Reading

    static func read(_ body: Any) -> Message? {
        guard let fields = body as? [String: Any], integer(fields["version"]) == 1, let kind = fields["kind"] as? String else { return nil }
        let names = Set(fields.keys).subtracting(["kind", "version"])
        switch kind {
        case "hello":
            guard names == ["appearance"], ["system", "light", "dark"].contains(fields["appearance"] as? String) else { return nil }
            return .hello
        case "bye":
            return names.isEmpty ? .bye : nil
        case "ready", "signedOut":
            guard names == ["sequence"], let number = integer(fields["sequence"]), number >= 1 else { return nil }
            return kind == "ready" ? .ready(number) : .signedOut(number)
        case "route":
            guard names == ["key", "title", "entry"], let key = fields["key"] as? String, isRouteKey(key),
                  let title = fields["title"] as? String, title.unicodeScalars.count <= 256,
                  ["push", "replace"].contains(fields["entry"] as? String) else { return nil }
            return .route(key)
        default:
            return nil
        }
    }

    /// A JavaScript whole number; `true` is not one.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    /// A plain absolute path of the page's own origin with an optional query (the spec's `isRouteKey`).
    static func isRouteKey(_ key: String) -> Bool {
        let scalars = key.unicodeScalars
        guard scalars.count <= 2048, key.hasPrefix("/"), !key.hasPrefix("//"),
              !scalars.contains(where: { $0 == "\\" || $0 == "#" || $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        return key.prefix { $0 != "?" }.split(separator: "/").allSatisfy { segment in
            guard let decoded = String(segment).removingPercentEncoding else { return false }
            return decoded != "." && decoded != ".." && !decoded.contains("\\")
        }
    }
}
