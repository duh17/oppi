import Foundation

// A server's tree of places and their items (`capabilities.places`), each watched over
// `WS /screens/stream` as an entry with a value of its own. Mirrors the Places part of
// `server/src/shared/types/screens.ts`; contract `protocol/screens.json` `places` (`ServerPlacesTests`).
// Ids are the server's: handed back, never read.

/// The entries a server with `capabilities.places` answers, scope `server`.
enum ServerPlaces {
    /// Page `tree`: a `PlaceTree`.
    static let treeEntry = "oppi.places"
    static let treePage = "tree"
    /// Page a place's id: a `PluginScreenPage` of what it holds.
    static let placeEntry = "oppi.place.page"
    /// The first `capabilities.places` version that answers it.
    static let placeEntryVersion = 2
    /// Page an item's id: a `PlaceItemPage`.
    static let itemEntry = "oppi.item"
    /// The `draws` of a watch: what a watch of the tree or a place's page draws, said only to a server with
    /// `capabilities.placeIcons`: it then sends the icon somebody chose for a place.
    static let drawsIcons = "icon"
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
        /// The server's own symbol for the place; it stands behind `icon`.
        var symbol: String?
        /// The icon somebody chose; one this app cannot read is `defaultValue`, which draws as none.
        var icon: IconChoice?
        var waiting: Int?
        /// Whether the server closes it to who only has a role above; nil when it does not say.
        var `private`: Bool?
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
        let parents = Self.parents(of: places, in: nodes)
        let inside = Dictionary(grouping: places.filter { parents[$0.id] != nil }) { parents[$0.id] ?? "" }
        var archived: Set<String> = []
        var left = places.filter { $0.archived == true }
        while let place = left.popLast() {
            if archived.insert(place.id).inserted { left += inside[place.id] ?? [] }
        }
        self.places = places
        self.nodes = nodes
        self.parents = parents
        self.inside = inside
        self.archived = archived
    }

    /// The parent of each place that has one here. Of a circle, the place listed last has none. Each place
    /// is walked once, however deep the tree is.
    private static func parents(of places: [Node], in nodes: [String: Node]) -> [String: String] {
        var parents = nodes.compactMapValues { place in place.parent.flatMap { nodes[$0]?.id } }
        let order = Dictionary(uniqueKeysWithValues: places.enumerated().map { ($1.id, $0) })
        var walked: Set<String> = []
        for place in places {
            var walk: [String] = []
            var next: String? = place.id
            while let id = next, walked.insert(id).inserted {
                walk.append(id)
                next = parents[id]
            }
            guard let next, let start = walk.firstIndex(of: next) else { continue }
            if let last = walk[start...].max(by: { order[$0, default: 0] < order[$1, default: 0] }) { parents[last] = nil }
        }
        return parents
    }

    static func == (one: Self, other: Self) -> Bool { one.places == other.places }

    subscript(id: String) -> Node? { nodes[id] }

    /// Archived itself, or inside a place that is.
    func isArchived(_ id: String) -> Bool { archived.contains(id) }

    /// Whether `id` can have an icon chosen, on a server that keeps them: one with a `symbol` has the
    /// server's own, and one in the Archive is only restored.
    func takesIcon(_ id: String) -> Bool { nodes[id].map { $0.symbol == nil && !isArchived(id) } ?? false }

    /// The places `id` is in, outermost first.
    func ancestors(of id: String) -> [Node] {
        guard let parent = parents[id] else { return [] }
        return sequence(first: parent, next: { parents[$0] }).compactMap { nodes[$0] }.reversed()
    }

    /// The place `id` is right inside.
    func parent(of id: String) -> Node? { parents[id].flatMap { nodes[$0] } }

    /// The places a list unfolds to show `id`, outermost first: an archived one's are in the Archive too.
    func path(to id: String) -> [Node] {
        ancestors(of: id).filter { isArchived($0.id) == isArchived(id) }
    }

    /// The places right inside `id` that are drawn there: an archived one is in the Archive, unless
    /// `id` is there too.
    func places(inside id: String) -> [Node] {
        (inside[id] ?? []).filter { isArchived($0.id) == isArchived(id) }
    }

    /// The tree's lines, `folded` saying which places hide what is inside them.
    func rows(folded: (String) -> Bool) -> [Row] {
        rows(from: places.filter { parents[$0.id] == nil && !isArchived($0.id) }, depth: 0, folded: folded)
    }

    /// The Archive's lines, one level in, under the Archive's own.
    func archiveRows(folded: (String) -> Bool) -> [Row] {
        rows(from: places.filter { place in
            isArchived(place.id) && !(parents[place.id].map(isArchived) ?? false)
        }, depth: 1, folded: folded)
    }

    var hasArchive: Bool { !archived.isEmpty }

    private func rows(from outermost: [Node], depth: Int, folded: (String) -> Bool) -> [Row] {
        var rows: [Row] = []
        var left = outermost.reversed().map { (node: $0, depth: depth) }
        while let (node, depth) = left.popLast() {
            let places = places(inside: node.id)
            let isFolded = !places.isEmpty && folded(node.id)
            rows.append(Row(
                node: node, depth: depth, hasPlacesInside: !places.isEmpty, isFolded: isFolded,
                waits: isFolded ? waits(within: node) : node.waiting ?? 0 > 0
            ))
            if !isFolded { left += places.reversed().map { ($0, depth + 1) } }
        }
        return rows
    }

    private func waits(within node: Node) -> Bool {
        var left = [node]
        while let place = left.popLast() {
            if place.waiting ?? 0 > 0 { return true }
            left += places(inside: place.id)
        }
        return false
    }
}

/// The one mark a session's row carries (`PluginScreenRow.mark`, `SessionStanding`); one at rest carries none.
enum SessionMark: String, Codable, Sendable {
    /// Something from it waits on the person.
    case needsYou = "needs_you"
    /// Its last run failed.
    case failed
    case working
    /// It answered since the person last read it.
    case unread
}

/// What a server that marks its sessions says of one: `mark` and `reason` in `GET /sessions/recent`
/// and session events. It knows what waits and what was read on any device, so it stands over what
/// this device makes out itself (`SessionStatusKind.resolve`).
struct SessionStanding: Equatable, Sendable {
    /// Nil: at rest.
    let mark: SessionMark?
    /// Why its last run failed, with the mark `failed` only.
    var reason: String? = nil
}

/// What an item opens as: the best of `PlaceItemPage.draws` the server can offer.
struct PlaceItemPage: Decodable, Equatable, Sendable {
    enum Step: Equatable, Sendable {
        /// The app's reader, by the file's `name`; another `rev` is another version of it.
        case file(name: String, rev: String, bytes: Int)
        case page(PluginScreenPage)
        /// The item's own page of the server's, as a part of the app (`WebPageViewController`).
        case dressed(ServerPageAddress)
        /// Nothing the app draws: where it opens, in the server's words when it has them.
        case elsewhere(message: String?)
    }

    /// The steps this app draws, best first, sent with an item's watch. A server's page needs the
    /// Navigation API, which WebKit has from iOS 26.2 on.
    static let draws: [String] = if #available(iOS 26.2, macOS 26.2, *) { ["file", "page", "dressed"] } else { ["file", "page"] }

    let title: String
    let step: Step
    /// Where the document of a `file` step is on the server's computer: what it links to and shows is beside it.
    let documentPath: String?
    /// Whether the server takes a pin of it: all but those it says it doesn't.
    let isPinnable: Bool

    private enum CodingKeys: CodingKey { case pinnable, title, show, name, rev, bytes, page, path, message }

    init(from decoder: Decoder) throws {
        let item = try decoder.container(keyedBy: CodingKeys.self)
        title = try item.decode(String.self, forKey: .title)
        isPinnable = try item.decodeIfPresent(Bool.self, forKey: .pinnable) ?? true
        let show = try item.decode(String.self, forKey: .show)
        documentPath = show == "file" ? try item.decodeIfPresent(String.self, forKey: .path) : nil
        step = switch show {
        case "file": .file(
            name: try item.decode(String.self, forKey: .name),
            rev: try item.decode(String.self, forKey: .rev),
            bytes: try item.decode(Int.self, forKey: .bytes)
        )
        case "page": .page(try item.decode(PluginScreenPage.self, forKey: .page))
        case "dressed":
            if let address = ServerPageAddress(try item.decode(String.self, forKey: .path)) { .dressed(address) } else { .elsewhere(message: nil) }
        default: .elsewhere(message: try? item.decode(String.self, forKey: .message))
        }
    }
}

/// Where one thing's own page is on its server: `/at/w/<place>/t/<thing>?app=<app>`, exactly. The page may
/// go from thing to thing inside its place; another place is another page.
struct ServerPageAddress: Equatable, Sendable {
    let place: String
    let thing: String
    private let app: String

    init?(_ path: String) {
        guard let match = path.wholeMatch(of: /\/at\/w\/([A-Za-z0-9_\-]{1,64})\/t\/([A-Za-z0-9_\-]{1,64})\?app=([a-z0-9.\-]{1,64})/) else { return nil }
        (place, thing, app) = (String(match.1), String(match.2), String(match.3))
    }

    private init(place: String, thing: String, app: String) {
        (self.place, self.thing, self.app) = (place, thing, app)
    }

    var path: String { "/at/w/\(place)/t/\(thing)?app=\(app)" }

    /// Thing `id` of the same place.
    func at(_ id: String) -> Self { Self(place: place, thing: id, app: app) }

    func isSamePlace(as other: Self) -> Bool { place == other.place && app == other.app }
}
