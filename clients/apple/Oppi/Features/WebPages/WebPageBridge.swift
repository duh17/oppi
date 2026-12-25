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
/// from the page, the window event `pi-host` to it. Of the bridge's own, only `hello`, `ready`, `bye`
/// and `signedOut` are read, and beside them what a server's page and this app say to each other: `oppi.page`
/// and `oppi.open`. Any other message, version, or shape is ignored.
struct WebPageBridge {
    static let handler = "piHost"
    /// Dispatches the argument `message` on the page's window.
    static let dispatch = "window.dispatchEvent(new CustomEvent('pi-host', { detail: message }))"

    enum Message: Equatable {
        case hello
        case ready(Int)
        case bye
        case signedOut(Int)
        /// `oppi.page`: what the page is now.
        case page(WebPageSaid)
        /// `oppi.open`: the page leads to a chat, a project or a thing that lives elsewhere.
        case open(PaneLink)
    }

    /// The number of the last values sent: grows, never restarts.
    private var sequence = 0
    private var lastHello: Int?

    /// Asks the page for `ready` with these values.
    mutating func hello(insets: UIEdgeInsets) -> [String: Any] {
        var message = numbered("hello", insets)
        message["capabilities"] = ["signIn"]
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
        guard let fields = body as? [String: Any], let kind = fields["kind"] as? String else { return nil }
        if kind == "oppi.open" { return link(fields["link"]).map(Message.open) }
        guard integer(fields["version"]) == 1 else { return nil }
        if kind == "oppi.page" { return WebPageSaid(fields).map(Message.page) }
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
        default:
            return nil
        }
    }

    /// A JavaScript whole number; `true` is not one.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    /// A link of a page's: to a chat, a project or a thing, and naming its server. No other link of the app's
    /// comes from a page: none that pairs, makes, asks or runs something.
    private static func link(_ value: Any?) -> PaneLink? {
        guard let text = value as? String, text.utf8.count <= 512, let url = URL(string: text),
              case .success(let link)? = PaneLinkCodec.decode(url), link.server != nil else { return nil }
        switch link.route {
        case .thing, .session, .sessions(_?): return link
        default: return nil
        }
    }
}
