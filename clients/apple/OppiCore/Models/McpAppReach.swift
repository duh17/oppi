import Foundation

/// The places a view of an MCP server's tool may reach, as its page declares them (`_meta.ui.csp`): what the person is asked
/// about, and all that the page's policy names. Every entry is checked, since it becomes part of a header: an exact
/// `https://host[:port]` or `https://*.host[:port]` (for connections `wss` too), never an address, a name of the person's own
/// network, or their server. One wrong entry refuses the page.
struct McpAppReach: Equatable, Sendable {
    /// Why a page's declaration isn't taken, in words for the person.
    enum Refusal: Error, Equatable, Sendable {
        case entry(String)
        case tooMany
        case frames
        case malformed
    }

    static let none = Self(connect: [], resource: [])
    private static let most = 30

    /// For connections (`connectDomains`).
    let connect: [String]
    /// For scripts, styles, pictures, fonts and media (`resourceDomains`).
    let resource: [String]

    var isEmpty: Bool { connect.isEmpty && resource.isEmpty }

    private init(connect: [String], resource: [String]) {
        self.connect = connect
        self.resource = resource
    }

    /// `csp` as the page's `_meta.ui.csp` has it; `ownHost`: the paired server's, which no page may name.
    init(csp: JSONValue?, ownHost: String?) throws(Refusal) {
        guard let csp, csp != .null else { self = .none; return }
        guard let fields = csp.objectValue else { throw .malformed }
        func entries(_ name: String) throws(Refusal) -> [String] {
            guard let value = fields[name], value != .null else { return [] }
            guard let list = value.arrayValue else { throw .malformed }
            var found: [String] = []
            for each in list {
                guard let text = each.stringValue else { throw .malformed }
                if !found.contains(text) { found.append(text) }
            }
            guard found.count <= Self.most else { throw .tooMany }
            return found
        }
        // Frames in the page, and another base for its addresses, aren't hosted.
        guard try entries("frameDomains").isEmpty, try entries("baseUriDomains").isEmpty else { throw .frames }
        func checked(_ name: String, _ schemes: [String]) throws(Refusal) -> [String] {
            var found: [String] = []
            for text in try entries(name) {
                guard let place = Self.place(text, schemes: schemes, ownHost: ownHost) else { throw .entry(text) }
                if !found.contains(place) { found.append(place) }
            }
            return found
        }
        connect = try checked("connectDomains", ["https", "wss"])
        resource = try checked("resourceDomains", ["https"])
    }

    /// `text` as the policy names it, nil when it isn't one place on the internet.
    static func place(_ text: String, schemes: [String], ownHost: String?) -> String? {
        guard text.utf8.count <= 300, let match = text.lowercased().wholeMatch(of: /([a-z]+):\/\/(\*\.)?([a-z0-9.-]+)(?::([0-9]{1,5}))?\/?/) else { return nil }
        let (_, scheme, wildcard, host, port) = match.output
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard schemes.contains(String(scheme)), labels.count >= 2, host.utf8.count <= 253,
              labels.allSatisfy({ (1 ... 63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-") }),
              // An address's last part is a number; a name's never is.
              let last = labels.last, last.contains(where: \.isLetter), !last.hasPrefix("0x"),
              !isPrivate(String(host)), ownHost?.lowercased() != String(host) else { return nil }
        if wildcard != nil, let ownHost, ownHost.lowercased().hasSuffix("." + host) { return nil }
        if let port, Int(port).map({ (1 ... 65535).contains($0) }) != true { return nil }
        let isUsualPort = port == nil || port == "443"
        return "\(scheme)://\(wildcard ?? "")\(host)\(isUsualPort ? "" : ":\(port ?? "")")"
    }

    /// Whether `host` is a name on the internet, none of the person's own network's and not their server's: where a view's
    /// link may lead.
    static func isPublic(_ host: String, ownHost: String?) -> Bool { place("https://\(host)", schemes: ["https"], ownHost: ownHost) != nil }

    /// Names that mean something in a home or a company's own network, or on the device.
    private static func isPrivate(_ host: String) -> Bool {
        ["localhost", "local", "internal", "intranet", "lan", "home", "corp", "private", "home.arpa", "ts.net", "test", "invalid", "onion"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The names a person reads, each once: `tiles.example.org`, `*.example.net`.
    var hosts: [String] {
        var found: [String] = []
        for each in connect + resource {
            let host = each.replacing(/^[a-z]+:\/\//, with: "")
            if !found.contains(host) { found.append(host) }
        }
        return found.sorted()
    }

    /// The page's whole policy. `ancestor`: the one page that may frame it.
    func contentSecurityPolicy(framedBy ancestor: String) -> String {
        func directive(_ name: String, _ always: String, _ places: [String]) -> String { ([name, always] + places).joined(separator: " ") }
        return [
            "default-src 'none'",
            directive("script-src", "'unsafe-inline' blob:", resource),
            directive("style-src", "'unsafe-inline'", resource),
            directive("img-src", "data: blob:", resource),
            directive("font-src", "data:", resource),
            directive("media-src", "data: blob:", resource),
            directive("connect-src", "data: blob:", connect),
            // A map's tiles are read in workers it writes itself; one has this very policy.
            "worker-src blob: data:",
            "frame-src 'none'", "object-src 'none'", "base-uri 'none'", "form-action 'none'",
            "frame-ancestors \(ancestor)",
        ].joined(separator: "; ")
    }

    /// The second lock: WebKit's own blocking rules, all addresses but these.
    var contentRules: String {
        let blocked = ["^https?://", "^wss?://"].map { rule($0, "block") }
        let open = Array(Set(connect + resource)).sorted().map { place in
            let parts = place.split(separator: "://", maxSplits: 1).map(String.init)
            let host = parts[1].hasPrefix("*.") ? "[^/@:]+\\\\." + escaped(String(parts[1].dropFirst(2))) : escaped(parts[1])
            return rule("^\(parts[0])://\(host)/", "ignore-previous-rules")
        }
        return "[" + (blocked + open).joined(separator: ",") + "]"
    }

    private func escaped(_ host: String) -> String { host.replacingOccurrences(of: ".", with: "\\\\.") }
    private func rule(_ filter: String, _ action: String) -> String {
        #"{"trigger":{"url-filter":"\#(filter)"},"action":{"type":"\#(action)"}}"#
    }
}
