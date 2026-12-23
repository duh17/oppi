import Foundation
import Testing
@testable import Oppi

/// The tree a sidebar draws from a server's flat list of places.
@Suite("Place tree")
struct PlaceTreeTests {
    private static func tree(_ places: [PlaceTree.Node]) -> PlaceTree { PlaceTree(places: places) }

    private static func node(_ id: String, in parent: String? = nil, waiting: Int? = nil, archived: Bool? = nil) -> PlaceTree.Node {
        .init(id: id, parent: parent, title: id.uppercased(), symbol: nil, waiting: waiting, archived: archived)
    }

    /// `  b` is `b` one level in.
    private static func lines(_ rows: [PlaceTree.Row]) -> [String] {
        rows.map { String(repeating: "  ", count: $0.depth) + $0.node.id }
    }

    @Test func placesNestInTheServersOrderWhateverOrderParentsComeIn() {
        let tree = Self.tree([Self.node("deep", in: "b"), Self.node("a"), Self.node("b", in: "a"), Self.node("a2", in: "a"), Self.node("c")])
        #expect(Self.lines(tree.rows { _ in false }) == ["a", "  b", "    deep", "  a2", "c"])
        #expect(Self.lines(tree.rows { $0 == "b" }) == ["a", "  b", "  a2", "c"])
        #expect(tree.ancestors(of: "deep").map(\.id) == ["a", "b"])
        #expect(tree.ancestors(of: "a").isEmpty)
    }

    @Test func aPlaceWithoutItsParentOrInACircleStandsAtTheTop() {
        let orphan = Self.tree([Self.node("a"), Self.node("lost", in: "nowhere"), Self.node("inside", in: "lost")])
        #expect(Self.lines(orphan.rows { _ in false }) == ["a", "lost", "  inside"])

        let circle = Self.tree([Self.node("x", in: "z"), Self.node("y", in: "x"), Self.node("z", in: "y"), Self.node("self", in: "self")])
        let rows = Self.lines(circle.rows { _ in false }).map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(rows.sorted() == ["self", "x", "y", "z"])
        #expect(circle.ancestors(of: "x").count < 3)

        // An id listed twice is one place: a diffable list traps on a repeat.
        #expect(Self.lines(Self.tree([Self.node("a"), Self.node("a")]).rows { _ in false }) == ["a"])
    }

    @Test func anArchivedPlaceTakesWhatIsInsideItToTheArchive() {
        let tree = Self.tree([
            Self.node("a"), Self.node("old", in: "a", archived: true), Self.node("inner", in: "old"), Self.node("kept", in: "a"),
            Self.node("gone", archived: true),
        ])
        #expect(Self.lines(tree.rows { _ in false }) == ["a", "  kept"])
        #expect(Self.lines(tree.archiveRows { _ in false }) == ["  old", "    inner", "  gone"])
        #expect(tree.isArchived("inner"))
        #expect(tree.places(inside: "a").map(\.id) == ["kept"])
        #expect(!Self.tree([Self.node("a")]).hasArchive)
    }

    @Test func aFoldedPlaceSaysWhatWaitsInsideIt() throws {
        let tree = Self.tree([Self.node("a"), Self.node("b", in: "a"), Self.node("c", in: "b", waiting: 1), Self.node("d", waiting: 0)])
        func waits(_ folded: Set<String>) -> [String] {
            tree.rows(folded: folded.contains).filter(\.waits).map(\.node.id)
        }
        #expect(waits([]) == ["c"])
        #expect(waits(["b"]) == ["b"])
        #expect(waits(["a"]) == ["a"])
    }

    // MARK: Contract

    private struct Contract: Decodable {
        struct Places: Decodable {
            let watches: [String: JSONValue]
            let tree: JSONValue
            let treeOps: [ConversationDocOp]
            let changed: JSONValue
            let place: JSONValue
            let items: [String: JSONValue]
        }
        let places: Places
    }

    private static func contract() throws -> Contract.Places {
        try JSONDecoder().decode(Contract.self, from: ProtocolFixtures.data("screens.json")).places
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
    }

    @Test func aRenameAMoveAndAnArchiveArriveAsOps() throws {
        let contract = try Self.contract()
        var replica = PluginScreenReplica()
        let before = try #require(try replica.apply(.value(watch: "w1", value: contract.tree), as: PlaceTree.self))
        #expect(Self.lines(before.rows { _ in false }) == ["global", "p-orchard", "  p-greenhouse", "    p-drip", "p-website"])
        let after = try #require(try replica.apply(.ops(watch: "w1", ops: contract.treeOps), as: PlaceTree.self))
        #expect(after == (try Self.decode(PlaceTree.self, contract.changed)))
        #expect(Self.lines(after.rows { _ in false }) == ["global", "p-website", "  p-greenhouse", "    p-drip"])
        #expect(after["p-greenhouse"]?.title == "Glasshouse")
        #expect(Self.lines(after.archiveRows { _ in false }) == ["  p-orchard"])
    }

    @Test func aPlaceAndEachStepOfAnItemReadFromTheServersBytes() throws {
        let contract = try Self.contract()
        let place = try Self.decode(PlacePage.self, contract.place)
        #expect(place.path == ["Orchard"])
        #expect(place.items.map(\.type) == ["Document", "Planner"])
        #expect(place.sessions.first?.session.workspaceId == "p-greenhouse")
        // The app's own word (busy), each of the server's, and the server's "none" for one that answered since.
        #expect(place.sessions.map { $0.mark(seenAt: .distantPast) } == [.working, .needsYou, .failed, .working, .unread, nil])
        #expect(place.sessions.compactMap(\.reason) == ["The model's sign-in has expired."])
        #expect(place.olderSessions == true)
        #expect(place.places == ["p-drip"])

        func step(_ name: String) throws -> PlaceItemPage.Step {
            try Self.decode(PlaceItemPage.self, #require(contract.items[name])).step
        }
        #expect(try step("file") == .file(name: "Vent Schedule.md", rev: "7", bytes: 412))
        #expect(try step("web") == .web(path: "/w/greenhouse?thing=beds"))
        #expect(try step("elsewhere") == .elsewhere(message: "Open it on the computer this server runs on."))
        guard case .page(let rows) = try step("page") else { Issue.record("not a page"); return }
        #expect(rows.sections.first?.rows.first?.label == "Tomato")
        // A step from a newer server.
        #expect(try Self.decode(PlaceItemPage.self, .object(["title": .string("T"), "show": .string("hologram")])).step == .elsewhere(message: nil))
    }

    private static func session(_ id: String, at time: Int, _ fields: String = "") throws -> PlaceSession {
        let json = #"{"id":"\#(id)","name":"\#(id)","status":"ready","createdAt":1,"lastActivity":\#(time),"messageCount":1,"tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0},"cost":0\#(fields)}"#
        return try JSONDecoder().decode(PlaceSession.self, from: Data(json.utf8))
    }

    @Test func aSessionCarriesTheServersMarkElseTheAppsOwn() throws {
        let seen = Date(timeIntervalSince1970: 5)
        func mark(_ fields: String) throws -> SessionMark? { try Self.session("s", at: 1000, fields).mark(seenAt: seen) }
        #expect(try mark("") == nil)
        #expect(try mark(#","lastAgentReplyAt":4000"#) == nil)
        #expect(try mark(#","lastAgentReplyAt":6000"#) == .unread)
        for (word, expected) in [("needs_you", SessionMark.needsYou), ("failed", .failed), ("working", .working), ("unread", .unread)] {
            #expect(try mark(#","mark":"\#(word)""#) == expected)
        }
        // The server's word goes first, its "none" included; a word this app does not know is none.
        #expect(try mark(#","lastAgentReplyAt":6000,"mark":null"#) == nil)
        #expect(try mark(#","lastAgentReplyAt":6000,"mark":"dreaming""#) == nil)
    }

    @Test func sessionsListNewestFirstWithTheMarkedOnesAboveTheNewestFew() throws {
        let sessions = try (1...8).map { try Self.session("s\($0)", at: $0 * 1000, [2, 5].contains($0) ? #","mark":"failed""# : #","mark":null"#) }
        let listed = PlaceSession.listed(sessions, few: 3) { $0.mark(seenAt: .distantFuture) }
        #expect(listed.shown.map(\.session.id) == ["s5", "s2", "s8", "s7", "s6"])
        #expect(listed.more.map(\.session.id) == ["s4", "s3", "s1"])
        #expect(PlaceSession.listed(sessions, few: .max) { _ in nil }.shown.count == 8)
    }

    @Test func theAppsWatchesMatchTheContract() throws {
        let watches = try Self.contract().watches
        func encoded(_ entry: String, _ page: String, draws: [String]? = nil) throws -> JSONValue {
            let message = PluginScreenClientMessage.watch(watch: "w1", entry: entry, scope: "server", page: page, draws: draws)
            return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(message))
        }
        #expect(try encoded(ServerPlaces.treeEntry, ServerPlaces.treePage) == watches["tree"])
        #expect(try encoded(ServerPlaces.placeEntry, "p-greenhouse") == watches["place"])
        #expect(try encoded(ServerPlaces.itemEntry, "i-vents", draws: PlaceItemPage.draws) == watches["item"])
    }
}
