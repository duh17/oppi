import Foundation
import Testing
import UIKit
@testable import Oppi

/// `protocol/screens.json`'s `project` page: what a place holds, as rows of the page vocabulary.
@MainActor
@Suite("Plugin screen project page")
struct PluginScreenProjectPageTests {
    private static let serverId = "sha256:orchard"
    /// When the page's rows count from (`PROJECT_AT`).
    private static let now = Date(timeIntervalSince1970: 1_766_394_000)

    private struct Shown {
        let screen: PluginScreenViewController
        let root: AppRootEnvironment
        let window: UIWindow
        let places: ScriptedPlaces

        @MainActor func button(_ id: String) -> UIButton? {
            screen.collectionView.visibleCells.flatMap(PluginScreenProjectPageTests.views).compactMap { $0 as? UIButton }
                .first { $0.accessibilityIdentifier == "screen.test.entry.list.\(id)" }
        }

        /// A session's row, which the list itself selects.
        @MainActor func session(_ id: String) -> UICollectionViewCell? {
            screen.collectionView.visibleCells.first { $0.accessibilityIdentifier == "screen.test.entry.list.sessions.\(id)" }
        }
    }

    private func end(_ shown: Shown) {
        hideTestWindow(shown.window)
    }

    private static func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }

    private static func page(_ name: String = "project") throws -> JSONValue {
        struct Fixture: Decodable { let pages: [String: JSONValue] }
        return try #require(try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json")).pages[name])
    }

    private static func json(_ value: JSONValue) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }

    private func show(size: UIContentSizeCategory = .large, keepsPlaces: Bool = true) async throws -> Shown {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set("test.entry", "list", Self.json(Self.page()))
        if !keepsPlaces { connection.serverCapabilities?.places = nil }
        let screen = PluginScreenViewController(
            entry: "test.entry", page: "list", title: "", root: root, connection: connection
        )
        screen.traitOverrides.preferredContentSizeCategory = size
        let window = makeSceneWindow()
        // A list makes only the cells that fit.
        window.frame.size.height = 2000
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        let shown = Shown(screen: screen, root: root, window: window, places: places)
        try #require(await settles(shown) { shown.button("notes.n-pump") != nil })
        return shown
    }

    private func settles(_ shown: Shown, _ ready: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) {
            shown.screen.updatePropertiesIfNeeded()
            shown.window.layoutIfNeeded()
            return ready()
        }
    }

    private func labels(_ row: UIView, in shown: Shown) -> [UILabel] {
        let cell = shown.screen.collectionView.visibleCells.first { row.isDescendant(of: $0) }
        return cell.map(Self.views)?.compactMap { $0 as? UILabel }.filter { $0.text?.isEmpty == false } ?? []
    }

    @Test func aSectionShowsItsFirstRowsAndTheRestOnATapThatHolds() async throws {
        let shown = try await show()
        defer { end(shown) }
        let screen = shown.screen
        let notes = try #require(screen.content?.sections.first { $0.id == "notes" })
        #expect(screen.items(in: "notes") == ["n-crates", "n-pump", "\u{1}morenotes"])
        #expect(screen.footer(of: notes) == nil, "it says where the list goes on past its end")
        let more = try #require(shown.button("notes.more"))
        #expect(more.accessibilityLabel == "Load more")
        more.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { screen.items(in: "notes") == ["n-crates", "n-pump", "n-frost", "\u{1}morenotes"] })

        // The next value of the page leaves it open.
        guard case .object(var fields) = try Self.page() else { return }
        fields["title"] = .string("Orchards")
        try shown.places.set("test.entry", "list", Self.json(.object(fields)))
        #expect(await settles(shown) { screen.title == "Orchards" })
        #expect(screen.items(in: "notes").count == 4)
    }

    private static let part = "p-orchard/notes/3"

    @Test func theNextPartOfASectionComesOnATapAndStaysCurrent() async throws {
        let shown = try await show()
        defer { end(shown) }
        let screen = shown.screen
        try shown.places.set("test.entry", Self.part, Self.json(Self.page("projectMore")))
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { screen.items(in: "notes").count == 4 })
        #expect(!shown.places.watched.contains("test.entry/\(Self.part)"), "asked for only when wanted")
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        // `n-frost` is on both parts, and shows once.
        #expect(await settles(shown) { screen.items(in: "notes") == ["n-crates", "n-pump", "n-frost", "n-saw", "\u{1}morenotes"] })
        #expect(shown.button("notes.more")?.accessibilityLabel == "Show less")
        #expect(screen.content?.sections.first { $0.id == "notes" }.flatMap(screen.footer) == "Older notes are on your computer.")

        // A row's action goes to the page that holds it.
        screen.act("oil", row: "n-saw", section: "notes")
        screen.act("water", row: "n-pump", section: "notes")
        #expect(await settles(shown) { Set(shown.places.acts) == ["test.entry/\(Self.part) oil n-saw", "test.entry/list water n-pump"] })

        // The part changes by itself, and names another after it.
        try shown.places.set("test.entry", Self.part, #"""
        {"title":"Orchard","sections":[{"id":"notes","rows":[{"kind":"item","id":"n-axe","title":"Axe"}],"more":{"title":"Load more","page":"p-orchard/notes/5"}}]}
        """#)
        #expect(await settles(shown) { screen.items(in: "notes") == ["n-crates", "n-pump", "n-frost", "n-axe", "\u{1}morenotes"] })

        // It rests while the page is covered, and comes back with it.
        let stack = try #require(shown.window.rootViewController as? UINavigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await settles(shown) { !shown.places.watched.contains { $0.hasPrefix("test.entry") } })
        stack.popViewController(animated: false)
        #expect(await settles(shown) { shown.places.watched.isSuperset(of: ["test.entry/list", "test.entry/\(Self.part)"]) })
    }

    /// Loads the part of `notes` after the page's own rows.
    private func loadPart(_ json: String, in shown: Shown) async throws {
        try shown.places.set("test.entry", Self.part, json)
        for count in [4, 5] {
            try #require(shown.button("notes.more")).sendActions(for: .touchUpInside)
            try #require(await settles(shown) { shown.screen.items(in: "notes").count == count })
        }
    }

    @Test func aDetailRowsActionInALaterPartGoesToThatPart() async throws {
        let shown = try await show()
        defer { end(shown) }
        // One of its detail rows has an id the first page has too: a list takes each id once.
        try await loadPart(#"""
        {"title":"Orchard","sections":[{"id":"notes","rows":[{"kind":"item","id":"n-saw","title":"Sharpen the saw","detail":[
        {"kind":"button","id":"d-file","title":"File it","action":"file"},{"kind":"value","id":"n-pump","title":"Pump","value":"off"}]}]}]}
        """#, in: shown)
        shown.screen.toggleDetail("n-saw")
        #expect(await settles(shown) { shown.screen.items(in: "notes").suffix(3) == ["n-saw", "d-file", "\u{1}morenotes"] })
        shown.screen.act("file", row: "d-file", section: "notes")
        #expect(await settles(shown) { shown.places.acts == ["test.entry/\(Self.part) file d-file"] })
    }

    /// From the end of the section the person is back at its first rows, and forth without the server.
    @Test func aSectionThatShowsAllOfItShowsLessAgain() async throws {
        let shown = try await show()
        defer { end(shown) }
        try await loadPart(Self.json(Self.page("projectMore")), in: shown)
        try #require(shown.button("notes.more")).sendActions(for: .touchUpInside)
        #expect(await settles(shown) { shown.screen.items(in: "notes") == ["n-crates", "n-pump", "\u{1}morenotes"] })
        #expect(shown.button("notes.more")?.accessibilityLabel == "Load more")
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { shown.screen.items(in: "notes").count == 5 })
        // What fits in the first rows has nothing to fold.
        try shown.places.set("test.entry", "list", #"{"title":"O","sections":[{"id":"notes","rows":[{"kind":"item","id":"n-pump","title":"Pump"}],"more":{"after":2,"title":"All 1"}}]}"#)
        #expect(await settles(shown) { shown.screen.items(in: "notes") == ["n-pump"] })
    }

    @Test func anotherOptionLeavesThePartsOfTheLastOne() async throws {
        let shown = try await show()
        defer { end(shown) }
        try await loadPart(Self.json(Self.page("projectMore")), in: shown)
        #expect(shown.places.watched.contains("test.entry/\(Self.part)"))
        try shown.places.set("test.entry", "other", #"{"title":"Other","sections":[]}"#)
        shown.screen.choose(try JSONDecoder().decode(
            PluginScreenPage.Switcher.Option.self, from: Data(#"{"id":"other","title":"Other","page":"other"}"#.utf8)
        ), in: "segment")
        #expect(await settles(shown) { shown.screen.title == "Other" })
        #expect(shown.places.watched.filter { $0.hasPrefix("test.entry") } == ["test.entry/other"])
    }

    /// Each pass looks every row up several times, so no lookup may scan the page.
    @Test func aLongPageFindsItsRowsAtOnce() async throws {
        let shown = try await show()
        defer { end(shown) }
        let rows = (0..<6000).map { #"{"kind":"item","id":"r\#($0)","title":"Row \#($0)","detail":[{"kind":"value","id":"d\#($0)","title":"D","value":"1"}]}"# }
        shown.screen.content = try JSONDecoder().decode(
            PluginScreenPage.self, from: Data(#"{"title":"Long","sections":[{"id":"long","rows":[\#(rows.joined(separator: ","))]}]}"#.utf8)
        )
        let time = ContinuousClock().measure {
            for number in 0..<6000 {
                #expect(shown.screen.locate("r\(number)")?.row.title == "Row \(number)")
                #expect(shown.screen.parent(of: "d\(number)")?.id == "r\(number)")
            }
        }
        #expect(time < .seconds(2))
    }

    /// As the app's own lists have it: the name may show, why it failed may not.
    @Test func aLockedSessionKeepsWhyItFailedToItself() async throws {
        let shown = try await show()
        let scope = ScopedLockScope.session(serverId: Self.serverId, sessionId: "s-pump")
        defer {
            ScopedLockService.shared.forgetSession(serverId: Self.serverId, sessionId: "s-pump")
            end(shown)
        }
        let row = try #require(shown.screen.sessionRow("s-pump"))
        shown.screen.query = "sign-in"
        #expect(shown.screen.matches(row))
        ScopedLockService.shared.lock(scope, workspaceId: "p-orchard")
        #expect(!shown.screen.matches(row))
        shown.screen.query = ""
        shown.screen.tickElapsed(at: Self.now)
        #expect(await settles(shown) { shown.session("s-pump")?.accessibilityValue?.hasPrefix("Failed, Locked, ") == true })
        #expect(shown.session("s-pump")?.accessibilityValue?.contains("sign-in") == false)
        #expect(labels(try #require(shown.session("s-pump")), in: shown).allSatisfy { $0.text?.contains("sign-in") != true })
    }

    /// A list draws its next row in any cell that is free, and a note or a failed action's words are no button.
    @Test func aCellThatWasASessionsRowIsNoButtonAfterwards() async throws {
        let shown = try await show()
        defer { end(shown) }
        let cell = try #require(shown.session("s-pump") as? SidebarListCell)
        #expect(cell.accessibilityTraits.contains(.button))
        ListScreen.staticRow(cell)
        #expect(!cell.accessibilityTraits.contains(.button))
    }

    @Test func aPartThatFailsSaysSoAndIsAskedForAgain() async throws {
        let shown = try await show()
        defer { end(shown) }
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { shown.screen.items(in: "notes").count == 4 })
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { shown.button("notes.more")?.accessibilityLabel == "Couldn\u{2019}t load more. Tap to try again." })
        #expect(shown.screen.items(in: "notes").count == 4, "what came stays")
        try shown.places.set("test.entry", Self.part, Self.json(Self.page("projectMore")))
        shown.button("notes.more")?.sendActions(for: .touchUpInside)
        #expect(await settles(shown) { shown.screen.items(in: "notes").contains("n-saw") })
    }

    @Test func aSearchFindsTheRowsThatWait() async throws {
        let shown = try await show()
        defer { end(shown) }
        guard case .object(var fields) = try Self.page() else { return }
        fields["search"] = .object(["prompt": .string("Search notes")])
        try shown.places.set("test.entry", "list", Self.json(.object(fields)))
        shown.screen.query = "frost"
        #expect(await settles(shown) { shown.screen.items(in: "notes") == ["n-frost"] })
    }

    @Test func aPastTimeIsWordedAndKeptCurrent() async throws {
        let shown = try await show()
        defer { end(shown) }
        let pump = try #require(shown.button("notes.n-pump"))
        #expect(shown.screen.isCounting, "the page's clock moves it on")
        shown.screen.tickElapsed(at: Self.now)
        #expect(labels(pump, in: shown).map(\.text) == ["Fix the pump", "42m ago"])
        #expect(pump.accessibilityValue == "42m ago")
        shown.screen.tickElapsed(at: Self.now.addingTimeInterval(3600))
        #expect(labels(pump, in: shown).last?.text == "1h ago")
    }

    @Test func anActionMayRefuseAFullSwipe() async throws {
        let shown = try await show()
        defer { end(shown) }
        let archive = try #require(shown.screen.rowActions(for: "n-pump").first)
        #expect(archive.title == "Archive" && !archive.performsWithFullSwipe)
    }

    @Test func anItemOpensAPlaceOrOneOfItsThings() async throws {
        let shown = try await show()
        defer { end(shown) }
        try #require(shown.button("projects.p-greenhouse")).sendActions(for: .touchUpInside)
        #expect(shown.root.navigation.workspaceStackRouteElements.last
            == .utility(.serverPlace(.init(serverId: Self.serverId, placeId: "p-greenhouse"))))
        try #require(shown.button("things.i-plan")).sendActions(for: .touchUpInside)
        let stack = try #require(shown.window.rootViewController as? UINavigationController)
        #expect(await settles(shown) { stack.topViewController is ServerItemViewController })
        #expect(stack.topViewController?.title == "Planting plan")
    }

    @Test func aSessionShowsItsMarkItsReasonAndItsTimeAndOpensItsChat() async throws {
        let shown = try await show()
        defer { end(shown) }
        let pump = try #require(shown.session("s-pump"))
        shown.screen.tickElapsed(at: Self.now)
        #expect(labels(pump, in: shown).map(\.text) == ["Fix the pump", "The model's sign-in has expired.", "5m ago", "Failed"])
        #expect(pump.accessibilityLabel == "Fix the pump")
        #expect(pump.accessibilityValue == "Failed, The model's sign-in has expired., 5m ago")
        #expect(shown.session("s-frost")?.accessibilityValue?.contains("ago") == true)

        let opened = TestOpenRequestRecorder()
        shown.root.opener._openRequestObserverForTesting = { opened.record($0) }
        let list = shown.screen.collectionView
        let place = try #require(shown.screen.indexPath(for: "s-pump"))
        try #require(shown.screen.collectionView(list, shouldSelectItemAt: place))
        shown.screen.collectionView(list, didSelectItemAt: place)
        let url = try #require(URL(string: "oppi://session/s-pump"))
        #expect(opened.requests == [AppOpenRequest(url: url, origin: .link, sourceServerID: Self.serverId)])
    }

    /// Archive is the app's own, on a server that keeps places, and never runs on a swipe alone. Another
    /// server's session has no action this page could not carry out.
    @Test(arguments: [true, false])
    func aSessionsSwipeAndMenuAreTheAppsOwn(keepsPlaces: Bool) async throws {
        let shown = try await show(keepsPlaces: keepsPlaces)
        defer { end(shown) }
        let row = try #require(shown.screen.sessionRow("s-heat"))
        let swipe = try #require(shown.screen.trailingSwipeActions(for: "s-heat"))
        #expect(swipe.actions.compactMap(\.title) == (keepsPlaces ? ["Archive"] : []))
        #expect(!swipe.performsFirstActionWithFullSwipe)
        func titles(_ element: UIMenuElement) -> [String] { (element as? UIMenu)?.children.flatMap(titles) ?? [element.title] }
        let menu = SessionListRowMenus.menu(for: shown.screen.session(of: row), actions: shown.screen.sessionRowActions(row), in: UIView())
        #expect(titles(menu) == (keepsPlaces ? ["Open", "Rename", "Lock", "Copy Session ID", "Archive"] : ["Open", "Lock", "Copy Session ID"]))
        // A press lands on the list's own row, not on a button that would keep it from the menu and the drag.
        let list = shown.screen.collectionView
        let cell = try #require(shown.session("s-heat"))
        #expect(!(list.hitTest(CGPoint(x: cell.frame.midX, y: cell.frame.midY), with: nil) is UIControl))
        let place = try #require(shown.screen.indexPath(for: "s-heat"))
        #expect(shown.screen.collectionView(list, contextMenuConfigurationForItemsAt: [place], point: .zero) != nil)
    }

    /// A name uses the width up to the time, two lines of it, and every line at the accessibility text sizes.
    @Test func aSessionsLongNameWrapsInTheWidthItHas() throws {
        func name(_ title: String, large: Bool) throws -> UILabel {
            let json = #"{"kind":"session","id":"s","title":"\#(title)","at":1000,"mark":"needs_you"}"#
            let line = PluginScreenStyle.session(
                try JSONDecoder().decode(PluginScreenRow.self, from: Data(json.utf8)), lock: .none, large: large, palette: ThemeID.dark.palette
            )
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(equalToConstant: 370).isActive = true
            let host = UIView(frame: CGRect(x: 0, y: 0, width: 370, height: 400))
            host.addSubview(line)
            NSLayoutConstraint.activate([line.topAnchor.constraint(equalTo: host.topAnchor), line.leadingAnchor.constraint(equalTo: host.leadingAnchor)])
            host.layoutIfNeeded()
            return try #require(Self.views(in: line).compactMap { $0 as? UILabel }.first { $0.text == title })
        }
        let line = try name("Pump", large: false).bounds.height
        #expect(try name("Order the new float switch", large: false).bounds.height == line)
        let long = "Which rows were left unfinished last winter and why, and who prunes them"
        #expect(try abs(name(long, large: false).bounds.height - 2 * line) < 2)
        #expect(try name(long, large: true).bounds.height > 1.5 * line)
    }

    @Test func atLargeTextATitleHasItsLinesAndItsTimeGoesUnderIt() async throws {
        for (size, isUnder) in [(UIContentSizeCategory.large, false), (.accessibilityLarge, true)] {
            let shown = try await show(size: size)
            defer { end(shown) }
            let labels = labels(try #require(shown.button("notes.n-pump")), in: shown)
            let frames = labels.map { $0.convert($0.bounds, to: nil) }
            try #require(frames.count == 2)
            #expect((frames[1].minY >= frames[0].maxY) == isUnder)
            #expect(labels[0].numberOfLines == (isUnder ? 0 : 2))
        }
    }
}
