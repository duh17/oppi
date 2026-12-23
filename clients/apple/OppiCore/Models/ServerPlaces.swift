import Foundation

// A server's tree of places and their items (`capabilities.places`), each watched over
// `WS /screens/stream` as an entry with a value of its own. Mirrors the Places part of
// `server/src/types/screens.ts`; contract `protocol/screens.json` `places` (`ServerPlacesTests`).
// Ids are the server's: handed back, never read.

/// The entries a server with `capabilities.places` answers, scope `server`.
enum ServerPlaces {
    /// Page `tree`: a `PlaceTree`.
    static let treeEntry = "oppi.places"
    static let treePage = "tree"
    /// Page a place's id: a `PlacePage`.
    static let placeEntry = "oppi.place"
    /// Page an item's id: a `PlaceItemPage`.
    static let itemEntry = "oppi.item"
}

/// Every place of a server, nested by `parent`, in the server's order.
///
/// A place whose parent the tree does not have stands at the top, and so does one whose parent
/// chain leads back to itself, so no place is ever left out. An archived place takes what is
/// inside it to the Archive.
struct PlaceTree: Decodable, Equatable, Sendable {
    struct Node: Decodable, Equatable, Sendable, Identifiable {
        let id: String
        var parent: String?
        let title: String
        var symbol: String?
        var waiting: Int?
        var archived: Bool?
    }

    /// One line of the tree as a list draws it.
    struct Row: Equatable, Sendable {
        let node: Node
        let depth: Int
        let hasPlacesInside: Bool
        let isFolded: Bool
        /// Something waits on the person here, or in a place folded away under it.
        let waits: Bool
    }

    let places: [Node]
    private let nodes: [String: Node]
    /// The parent each place is drawn under; a place at the top has none.
    private let parents: [String: String]
    private let inside: [String: [Node]]
    private let archived: Set<String>

    private enum CodingKeys: CodingKey { case places }

    init(from decoder: Decoder) throws {
        self.init(places: try decoder.container(keyedBy: CodingKeys.self).decode([Node].self, forKey: .places))
    }

    init(places listed: [Node]) {
        var nodes: [String: Node] = [:]
        let places = listed.filter { place in
            defer { if nodes[place.id] == nil { nodes[place.id] = place } }
            return nodes[place.id] == nil
        }
        var parents: [String: String] = [:]
        for place in places {
            guard let parent = place.parent, nodes[parent] != nil,
                  !sequence(first: parent, next: { parents[$0] }).contains(place.id) else { continue }
            parents[place.id] = parent
        }
        self.places = places
        self.nodes = nodes
        self.parents = parents
        inside = Dictionary(grouping: places.filter { parents[$0.id] != nil }) { parents[$0.id] ?? "" }
        archived = Set(places.map(\.id).filter { id in
            sequence(first: id, next: { parents[$0] }).contains { nodes[$0]?.archived == true }
        })
    }

    static func == (one: Self, other: Self) -> Bool { one.places == other.places }

    subscript(id: String) -> Node? { nodes[id] }

    /// Archived itself, or inside a place that is.
    func isArchived(_ id: String) -> Bool { archived.contains(id) }

    /// The places `id` is in, outermost first.
    func ancestors(of id: String) -> [Node] {
        guard let parent = parents[id] else { return [] }
        return sequence(first: parent, next: { parents[$0] }).compactMap { nodes[$0] }.reversed()
    }

    /// The places right inside `id` that are drawn there: an archived one is in the Archive, unless
    /// `id` is there too.
    func places(inside id: String) -> [Node] {
        (inside[id] ?? []).filter { isArchived($0.id) == isArchived(id) }
    }

    /// The tree's lines, `folded` saying which places hide what is inside them.
    func rows(folded: (String) -> Bool) -> [Row] {
        places.filter { parents[$0.id] == nil && !isArchived($0.id) }.flatMap { rows(from: $0, depth: 0, folded: folded) }
    }

    /// The Archive's lines, one level in, under the Archive's own.
    func archiveRows(folded: (String) -> Bool) -> [Row] {
        places.filter { place in
            isArchived(place.id) && !(parents[place.id].map(isArchived) ?? false)
        }.flatMap { rows(from: $0, depth: 1, folded: folded) }
    }

    var hasArchive: Bool { !archived.isEmpty }

    private func rows(from node: Node, depth: Int, folded: (String) -> Bool) -> [Row] {
        let places = places(inside: node.id)
        let isFolded = !places.isEmpty && folded(node.id)
        let row = Row(
            node: node, depth: depth, hasPlacesInside: !places.isEmpty, isFolded: isFolded,
            waits: isFolded ? waits(within: node) : node.waiting ?? 0 > 0
        )
        return [row] + (isFolded ? [] : places.flatMap { rows(from: $0, depth: depth + 1, folded: folded) })
    }

    private func waits(within node: Node) -> Bool {
        node.waiting ?? 0 > 0 || places(inside: node.id).contains(where: waits(within:))
    }
}

/// One place's page.
struct PlacePage: Decodable, Equatable, Sendable {
    let title: String
    /// The titles of the places it is in, outermost first.
    let path: [String]
    let items: [PlaceItem]
    let sessions: [PlaceSession]
    /// The places right inside it, by id; the tree names them.
    let places: [String]
    /// It has older sessions than the ones listed.
    var olderSessions: Bool?
}

/// The one mark a session of a place carries; one at rest carries none.
enum SessionMark: String, Decodable, Sendable {
    /// Something from it waits on the person.
    case needsYou = "needs_you"
    /// Its last run failed.
    case failed
    case working
    /// It answered since the person last read it.
    case unread
}

/// A session as its place lists it.
struct PlaceSession: Decodable, Equatable, Sendable {
    let session: Session
    /// The server's own word on the mark: `null` is none. A server that leaves `mark` out leaves it to
    /// the app.
    private let serverMark: SessionMark??
    /// Why its last run failed.
    let reason: String?

    private enum CodingKeys: CodingKey { case mark, reason }

    init(from decoder: Decoder) throws {
        session = try SessionSummary(from: decoder).session
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        serverMark = fields.contains(.mark) ? .some(try? fields.decode(SessionMark.self, forKey: .mark)) : nil
        reason = try? fields.decode(String.self, forKey: .reason)
    }

    /// `seenAt`: when this device last showed the session.
    func mark(seenAt: Date) -> SessionMark? {
        if let serverMark { return serverMark }
        switch session.status {
        case .starting, .busy: return .working
        case .ready, .stopping, .stopped, .error, .unknown: break
        }
        return session.lastAgentReplyAt.map { $0 > seenAt } == true ? .unread : nil
    }

    /// Newest first, the ones with a mark above the rest, and how many of the rest fold: all but the
    /// newest `few`.
    static func listed(_ sessions: [Self], few: Int, mark: (Self) -> SessionMark?) -> (shown: [Self], more: [Self]) {
        let newest = sessions.sorted { ($0.session.lastActivity, $0.session.id) > ($1.session.lastActivity, $1.session.id) }
        let quiet = newest.filter { mark($0) == nil }
        return (newest.filter { mark($0) != nil } + quiet.prefix(few), Array(quiet.dropFirst(few)))
    }
}

struct PlaceItem: Decodable, Equatable, Sendable {
    let id: String
    let title: String
    /// An SF Symbol.
    let symbol: String
    /// What it is, in the server's word for the person: shown, never compared.
    let type: String
}

/// What an item opens as: the best of `PlaceItemPage.draws` the server can offer.
struct PlaceItemPage: Decodable, Equatable, Sendable {
    enum Step: Equatable, Sendable {
        /// The app's reader, by the file's `name`; another `rev` is another version of it.
        case file(name: String, rev: String, bytes: Int)
        case page(PluginScreenPage)
        /// A web page of the server's, opened with its `path` (`WebPageViewController`).
        case web(path: String)
        /// Nothing the app draws: where it opens, in the server's words when it has them.
        case elsewhere(message: String?)
    }

    /// The steps this app draws, best first, sent with an item's watch.
    static let draws = ["file", "page", "web"]

    let title: String
    let step: Step

    private enum CodingKeys: CodingKey { case title, show, name, rev, bytes, page, path, message }

    init(from decoder: Decoder) throws {
        let item = try decoder.container(keyedBy: CodingKeys.self)
        title = try item.decode(String.self, forKey: .title)
        step = switch try item.decode(String.self, forKey: .show) {
        case "file": .file(
            name: try item.decode(String.self, forKey: .name),
            rev: try item.decode(String.self, forKey: .rev),
            bytes: try item.decode(Int.self, forKey: .bytes)
        )
        case "page": .page(try item.decode(PluginScreenPage.self, forKey: .page))
        case "web": .web(path: try item.decode(String.self, forKey: .path))
        default: .elsewhere(message: try? item.decode(String.self, forKey: .message))
        }
    }
}
