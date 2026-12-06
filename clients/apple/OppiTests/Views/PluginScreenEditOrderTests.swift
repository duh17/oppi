import Foundation
import Testing
@testable import Oppi

/// Edit on a plugin page (`PluginScreenEditOrder`): what a drag leaves, what Done sends the page's
/// edit action, and how the order meets a page that changed meanwhile.
@Suite("Plugin screen Edit order")
struct PluginScreenEditOrderTests {
    private static func page(_ sections: [(id: String, reorderable: Bool, items: [String])]) throws -> PluginScreenPage {
        let value = JSONValue.object([
            "title": .string("Groups"),
            "sections": .array(sections.map { section in
                .object([
                    "id": .string(section.id),
                    "reorderable": .bool(section.reorderable),
                    "rows": .array(section.items.map { id in
                        .object(["kind": .string("item"), "id": .string(id), "title": .string(id)])
                    }),
                ])
            }),
        ])
        return try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(value))
    }

    private static let groups: [(id: String, reorderable: Bool, items: [String])] = [
        ("docs", true, ["a", "b", "c"]),
        ("reading", true, ["d"]),
        ("pinned", false, ["e"]),
        ("empty", true, []),
    ]

    @Test func doneSendsNothingWhenNothingMoved() throws {
        let page = try Self.page(Self.groups)
        var order = PluginScreenEditOrder(page)
        // A drag that put everything back where it was.
        order.take([("docs", ["a", "b", "c"]), ("reading", ["d"]), ("empty", [])])
        #expect(order.changes(from: page).isEmpty)
    }

    @Test func aSectionIdListedTwiceKeepsItsFirstSection() throws {
        let page = try Self.page([("docs", true, ["a", "b"]), ("docs", true, ["c"])])
        let order = PluginScreenEditOrder(page)
        #expect(order.items(in: page.sections[0], of: page) == ["a", "b"])
        #expect(order.section(of: "a") == "docs" && order.section(of: "c") == nil)
    }

    @Test func aMoveWithinASectionSendsThatSectionWhole() throws {
        let page = try Self.page(Self.groups)
        var order = PluginScreenEditOrder(page)
        order.take([("docs", ["c", "a", "b"]), ("reading", ["d"])])
        #expect(order.changes(from: page) == [PluginScreenOrder(section: "docs", items: ["c", "a", "b"])])
    }

    @Test func aMoveAcrossSectionsSendsBothInThePagesOrder() throws {
        let page = try Self.page(Self.groups)
        var order = PluginScreenEditOrder(page)
        // Into the empty section, past the drop line the list shows there, which is no item.
        order.take([("docs", ["a", "c"]), ("reading", ["d"]), ("empty", ["b", "\u{1}failure"])])
        #expect(order.changes(from: page) == [
            PluginScreenOrder(section: "docs", items: ["a", "c"]),
            PluginScreenOrder(section: "empty", items: ["b"]),
        ])
        #expect(order.section(of: "b") == "empty")
        // A section Edit does not move keeps its items whatever the list reported.
        order.take([("pinned", ["e", "a"])])
        #expect(!order.moves("pinned") && order.section(of: "e") == nil)
    }

    @Test func thePageChangingMeanwhileKeepsTheMovesAndItsNewItems() throws {
        var order = PluginScreenEditOrder(try Self.page(Self.groups))
        order.take([("docs", ["b", "a", "c"]), ("reading", ["d"])])
        // Another device removed `a` and added `f` while the person edited.
        let changed = try Self.page([("docs", true, ["b", "c", "f"]), ("reading", true, ["d"]), ("pinned", false, ["e"]), ("empty", true, [])])
        let docs = try #require(changed.sections.first)
        #expect(order.items(in: docs, of: changed) == ["b", "c", "f"])
        let pinned = try #require(changed.sections.first { $0.id == "pinned" })
        #expect(order.items(in: pinned, of: changed) == ["e"])
    }
}

/// What a plugin page keeps on the device: a view's folds by server, view and scope, the same on
/// every page of the view, and its switcher choice by the page it opened from too.
@Suite("Plugin screen device memory")
struct PluginScreenDeviceMemoryTests {
    @Test func foldsAreTheViewsAndChoicesThePagesOnEachServerAndScope() throws {
        let suite = "PluginScreenDeviceMemoryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = PluginScreenDeviceMemory(defaults: defaults)
        memory.setFolded(true, section: "docs", server: "s1", entry: "groups", scope: "server")
        memory.setFolded(false, section: "code", server: "s1", entry: "groups", scope: "server")
        memory.choose("work", switcher: "segment", server: "s1", entry: "groups", scope: "server", page: "list")
        // A later launch reads them back.
        let later = PluginScreenDeviceMemory(defaults: defaults)
        #expect(later.folds(server: "s1", entry: "groups", scope: "server") == ["docs": true, "code": false])
        #expect(later.chosenOption(switcher: "segment", server: "s1", entry: "groups", scope: "server", page: "list") == "work")
        // Another server, view, workspace or switcher keeps its own.
        #expect(later.folds(server: "s2", entry: "groups", scope: "server").isEmpty)
        #expect(later.folds(server: "s1", entry: "other", scope: "server").isEmpty)
        #expect(later.folds(server: "s1", entry: "groups", scope: "workspace:w1").isEmpty)
        #expect(later.chosenOption(switcher: "other", server: "s1", entry: "groups", scope: "server", page: "list") == nil)
        #expect(later.chosenOption(switcher: "segment", server: "s1", entry: "groups", scope: "server", page: "other") == nil)
        // A chat view folds alike in every chat.
        memory.setFolded(true, section: "docs", server: "s1", entry: "groups.chat", scope: "session:a")
        #expect(later.folds(server: "s1", entry: "groups.chat", scope: "session:b") == ["docs": true])
        // Ids holding the separator stay apart.
        #expect(
            PluginScreenDeviceMemory.key("folds", server: "a|b", entry: "c", scope: "d")
                != PluginScreenDeviceMemory.key("folds", server: "a", entry: "b|c", scope: "d")
        )
    }
}
