import Foundation

// A request that takes a yes signed on this device (`RequestApprovalsCapability` in
// `server/src/shared/types/capabilities.ts`): all of it as the server answers for one id, and the lines a yes and a new key
// are signed over. The app writes the lines itself, from what it shows and what it pinned; it never signs a text a server sent.

/// What `GET /requests/<id>/approval` answers.
struct RequestApproval: Decodable, Equatable, Sendable {
    let card: Card
    /// Of all the card shows and of what a yes to it does.
    let print: String
    /// The name (thumbprint) of the key this device enrolled there; nil while it has none.
    var approvalKey: String?

    /// `facts` keep the server's order. `context` and `verbatim` are the asker's own words; every other word is the server's.
    struct Card: Decodable, Equatable, Sendable {
        struct Source: Decodable, Equatable, Sendable {
            let who: String
            let place: String
            let session: String?
            let at: Double
        }

        struct Fact: Decodable, Equatable, Sendable {
            let label: String
            let value: String
        }

        struct Verbatim: Decodable, Equatable, Sendable {
            let title: String
            let text: String
        }

        let request: String
        let version: Int
        let headline: String
        let source: Source
        let facts: [Fact]
        let context: String?
        let verbatim: Verbatim?
        /// Why it can't be approved on a device, in the server's words.
        let blocked: String?
        let expiresAt: Double
        /// It has another version or a field this app does not draw, so a yes would cover something nobody read.
        let saysMore: Bool

        private enum Keys: String, CodingKey { case request, version, headline, source, facts, context, verbatim, blocked, expiresAt }

        /// `type` names the request's kind for programs, and `approve` is a word for the button, which here says how it is approved.
        private static let drawn: Set = [
            "request", "version", "type", "headline", "source", "facts", "context", "verbatim", "approve", "blocked", "expiresAt",
        ]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            request = try container.decode(String.self, forKey: .request)
            version = try container.decode(Int.self, forKey: .version)
            headline = try container.decode(String.self, forKey: .headline)
            source = try container.decode(Source.self, forKey: .source)
            facts = try container.decode([Fact].self, forKey: .facts)
            context = try container.decodeIfPresent(String.self, forKey: .context)
            verbatim = try container.decodeIfPresent(Verbatim.self, forKey: .verbatim)
            blocked = try container.decodeIfPresent(String.self, forKey: .blocked)
            expiresAt = try container.decode(Double.self, forKey: .expiresAt)
            guard case .object(let fields) = try JSONValue(from: decoder) else { throw APIError.invalidResponse }
            func has(_ value: JSONValue?, only names: Set<String>) -> Bool {
                guard case .object(let fields)? = value else { return true }
                return names.isSuperset(of: fields.keys)
            }
            var allFacts: [JSONValue] = []
            if case .array(let facts)? = fields["facts"] { allFacts = facts }
            saysMore = version != 1 || !Self.drawn.isSuperset(of: fields.keys)
                || !has(fields["source"], only: ["who", "place", "session", "at"])
                || !has(fields["verbatim"], only: ["title", "text"])
                || allFacts.contains { !has($0, only: ["label", "value"]) }
        }
    }
}

/// What this device signs for approvals, as the server builds the same lines. Nil when a part isn't one line with something in
/// it: a line of its own in a server's answer would make the signature say something else.
enum ApprovalLines {
    /// A yes to `card`, as `print` stands for all of it.
    static func yes(to card: RequestApproval.Card, print: String, person: String, device: String, server: String, nonce: String) -> Data? {
        joined(["oppi-request-approval-v1", "yes", card.request, String(card.version), print, person, device, server, nonce])
    }

    /// The device's first key for approvals there, named by its thumbprint: there is none before it.
    static func firstKey(_ thumbprint: String, person: String, device: String, server: String, nonce: String) -> Data? {
        joined(["oppi-approval-key-v1", device, person, server, thumbprint, "none", nonce])
    }

    private static func joined(_ lines: [String]) -> Data? {
        lines.contains { $0.isEmpty || $0.contains(where: \.isNewline) } ? nil : Data(lines.joined(separator: "\n").utf8)
    }
}
