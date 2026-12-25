import Foundation

extension WebOrigin {
    /// The `claimed` origins a server may have for its own: the address it was paired at, and loopback
    /// ones, which count in its own text alone (`owner`). Its word for any other is worth nothing: it
    /// could claim any site, and be sent every link to it.
    static func credible(_ claimed: [String], of baseURL: URL?) -> [String] {
        let paired = Self(baseURL)
        return claimed.filter { text in
            guard let origin = Self(URL(string: text)) else { return false }
            return origin == paired || PaneWebAddress.isLoopback(host: origin.host)
        }
    }

    /// The server among `claims` (its web origins by server, `capabilities.things.origins`) whose own page
    /// `url` is, asked before it opens as a web page. In `source`'s own text its own claim counts.
    /// Elsewhere a claim counts only when it is the only one, and never for a loopback address, which
    /// names whatever computer reads it. An address with user-info is nobody's.
    static func owner(of url: URL, claims: [String: [String]], source: String?) -> String? {
        guard let origin = Self(url), url.user() == nil, url.password() == nil else { return nil }
        let owners = claims.filter { $0.value.contains { Self(URL(string: $0)) == origin } }.keys
        if let source, owners.contains(source) { return source }
        guard owners.count == 1, !PaneWebAddress.isLoopback(host: origin.host) else { return nil }
        return owners.first
    }
}
