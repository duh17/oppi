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

    @Test func ofACircleTheOneListedLastStandsAtTheTop() {
        let tree = Self.tree([Self.node("x", in: "z"), Self.node("under", in: "y"), Self.node("z", in: "y"), Self.node("y", in: "x")])
        #expect(Self.lines(tree.rows { _ in false }) == ["y", "  under", "  z", "    x"])
    }

    @Test func thePathToAnArchivedPlaceStaysInTheArchive() {
        let tree = Self.tree([
            Self.node("a"), Self.node("b", in: "a"), Self.node("c", in: "b"),
            Self.node("old", in: "a", archived: true), Self.node("inner", in: "old"),
        ])
        #expect(tree.path(to: "c").map(\.id) == ["a", "b"])
        #expect(tree.path(to: "inner").map(\.id) == ["old"])
        #expect(tree.path(to: "old").isEmpty)
        #expect(tree.path(to: "gone").isEmpty)
        #expect(tree.parent(of: "c")?.id == "b")
    }

    // MARK: Folds

    @Test func everyPlaceIsFoldedButThePathReachedUnlessThePersonSaidOtherwise() {
        let tree = Self.tree([
            Self.node("a"), Self.node("b", in: "a"), Self.node("c", in: "b"), Self.node("d"), Self.node("e", in: "d"),
        ])
        var folds = ProjectFolds()
        #expect(Self.lines(tree.rows(folded: folds.isFolded)) == ["a", "d"])

        folds.reach(tree.path(to: "c"))
        #expect(Self.lines(tree.rows(folded: folds.isFolded)) == ["a", "  b", "    c", "d"])
        #expect(folds.holder(of: tree.path(to: "c")) == nil)
        // Another project opens: the first path stays as it is.
        folds.reach(tree.path(to: "e"))
        #expect(Self.lines(tree.rows(folded: folds.isFolded)) == ["a", "  b", "    c", "d", "  e"])
        // Nothing opened by itself becomes the person's choice.
        #expect(folds.chosen.isEmpty)

        // The person's choice wins, before and after the path was reached.
        folds.chosen = ["a": true, "d": false]
        folds.reach(tree.path(to: "c"))
        #expect(Self.lines(tree.rows(folded: folds.isFolded)) == ["a", "d", "  e"])
        #expect(folds.holder(of: tree.path(to: "c")) == "a")
        folds.chosen = ["b": true]
        #expect(folds.holder(of: tree.path(to: "c")) == "b")
    }

    // MARK: Any depth and length

    @Test func theIndentEndsAfterThreeStepsAndTheRowThenNamesItsParent() {
        #expect((0...6).map { ProjectLevel.indent($0, isLarge: false) } == [0, 20, 40, 60, 60, 60, 60])
        #expect((0...5).map(ProjectLevel.namesParent) == [false, false, false, false, true, true])
        #expect(ProjectLevel.indent(40, isLarge: true) < ProjectLevel.indent(3, isLarge: false))
    }

    /// Each place is asked for once, whatever the shape: a chain, or many beside each other.
    @Test(arguments: [40, 500]) func aDeepOrLongTreeIsReadOnePlaceAtATime(levels: Int) {
        let count = 500
        // Listed innermost first, the harder order.
        let places = (0..<count).reversed().map { Self.node("p\($0)", in: $0 % levels == 0 ? nil : "p\($0 - 1)", waiting: $0 == count - 1 ? 1 : nil) }
        let tree = Self.tree(places)
        var asked = 0
        let open = tree.rows { _ in asked += 1; return false }
        #expect(open.count == count && asked < count)
        #expect(open.map(\.depth).max() == levels - 1)
        #expect(open.filter(\.waits).map(\.node.id) == ["p\(count - 1)"])

        let folded = tree.rows { _ in true }
        #expect(folded.count == (count + levels - 1) / levels)
        #expect(folded.filter(\.waits).count == 1)
        #expect(tree.path(to: "p\(levels - 1)").count == levels - 1)

        let archived = Self.tree(places.map { Self.node($0.id, in: $0.parent, archived: $0.parent == nil) })
        #expect(archived.rows { _ in false }.isEmpty)
        #expect(archived.archiveRows { _ in false }.count == count)
    }

    // MARK: Contract

    private struct Contract: Decodable {
        struct Places: Decodable {
            let watches: [String: JSONValue]
            let tree: JSONValue
            let treeWithIcons: JSONValue
            let treeOps: [ConversationDocOp]
            let changed: JSONValue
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
        #expect(before.places.map(\.private) == [nil, true, false, nil, nil])
        #expect(Self.lines(before.rows { _ in false }) == ["global", "p-orchard", "  p-greenhouse", "    p-drip", "p-website"])
        let after = try #require(try replica.apply(.ops(watch: "w1", ops: contract.treeOps), as: PlaceTree.self))
        #expect(after == (try Self.decode(PlaceTree.self, contract.changed)))
        #expect(Self.lines(after.rows { _ in false }) == ["global", "p-website", "  p-greenhouse", "    p-drip"])
        #expect(after["p-greenhouse"]?.title == "Glasshouse")
        #expect(Self.lines(after.archiveRows { _ in false }) == ["  p-orchard"])
    }

    @Test func eachStepOfAnItemReadsFromTheServersBytes() throws {
        let contract = try Self.contract()
        func step(_ name: String) throws -> PlaceItemPage.Step {
            try Self.decode(PlaceItemPage.self, #require(contract.items[name])).step
        }
        #expect(try step("file") == .file(name: "Vent Schedule.md", rev: "7", bytes: 412))
        #expect(try contract.items.compactMapValues { try Self.decode(PlaceItemPage.self, $0).documentPath } == ["document": "/srv/skills/prune/SKILL.md"])
        #expect(try step("dressed") == .dressed(try #require(ServerPageAddress("/at/w/p-greenhouse/t/i-beds?app=oppi.mobile.thing"))))
        #expect(try step("elsewhere") == .elsewhere(message: "Open it on the computer this server runs on."))
        guard case .page(let rows) = try step("page") else { Issue.record("not a page"); return }
        #expect(rows.sections.first?.rows.first?.label == "Tomato")
        // All but what the server says takes none can be pinned.
        #expect(try contract.items.filter { try !Self.decode(PlaceItemPage.self, $0.value).isPinnable }.map(\.key) == ["unpinnable"])
        // A step from a newer server.
        #expect(try Self.decode(PlaceItemPage.self, .object(["title": .string("T"), "show": .string("hologram")])).step == .elsewhere(message: nil))
    }

    @Test func theIconsPeopleChoseReadFromTheServersBytes() throws {
        let tree = try Self.decode(PlaceTree.self, Self.contract().treeWithIcons)
        let picture = "ia_" + String(repeating: "A", count: 43)
        #expect(tree.places.map(\.icon) == [nil, .emoji("🍎"), .symbol("leaf"), nil, .image(assetId: picture)])
        #expect(tree.places.map(\.symbol) == ["globe", nil, nil, nil, nil])
    }

    /// An icon this app cannot read, or a `symbol` beside one, leaves the place in the tree.
    @Test func anIconIsReadAndAnUnknownKindOfItIsNone() throws {
        let tree = try JSONDecoder().decode(PlaceTree.self, from: Data(#"""
        {"places":[
          {"id":"g","title":"Global","symbol":"globe"},
          {"id":"a","title":"Orchard","icon":{"kind":"emoji","value":"🌱"}},
          {"id":"b","title":"Website","icon":{"kind":"symbol","name":"leaf"}},
          {"id":"c","title":"Later","icon":{"kind":"hologram","name":"leaf"}},
          {"id":"d","title":"Odd","icon":"leaf"},
          {"id":"e","title":"Bare"},
          {"id":"f","title":"Old","archived":true}
        ]}
        """#.utf8))
        #expect(tree.places.map(\.icon) == [nil, .emoji("🌱"), .symbol("leaf"), .defaultValue, .defaultValue, nil, nil])
        // The server's own symbol is not the person's to change, and the Archive only restores.
        #expect(tree.places.filter { tree.takesIcon($0.id) }.map(\.id) == ["a", "b", "c", "d", "e"])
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
        let icons = [ServerPlaces.drawsIcons]
        #expect(try encoded(ServerPlaces.treeEntry, ServerPlaces.treePage, draws: icons) == watches["treeWithIcons"])
        #expect(try encoded(ServerPlaces.placeEntry, "p-greenhouse", draws: icons) == watches["placeWithIcons"])
    }
}
