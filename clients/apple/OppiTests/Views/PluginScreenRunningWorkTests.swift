import Foundation
import Testing
import UIKit
@testable import Oppi

/// Running work on a plugin page, drawn from `protocol/screens.json`'s `runningWork` page (background
/// jobs): an item's count, bar and Stop, its output behind a chevron, a section that opens folded,
/// and a section of place tiles. Every count on the page moves with the page's one clock, and only while the
/// page shows; Stop asks first and then sends `act` for its row with no values of the app's.
@MainActor
@Suite("Plugin screen running work", .serialized)
struct PluginScreenRunningWorkTests {
    private static let entry = "test.entry"

    /// The running-work page with every `since` moved to `start`, so its counts read from it.
    private static func runningWork(since start: Date) throws -> JSONValue {
        struct Fixture: Decodable { let pages: [String: JSONValue] }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
        let ms = start.timeIntervalSince1970 * 1000
        func moved(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(let fields):
                .object(Dictionary(uniqueKeysWithValues: fields.map { key, field in
                    (key, key == "since" ? .number(ms) : moved(field))
                }))
            case .array(let items): .array(items.map(moved))
            default: value
            }
        }
        return moved(try #require(fixture.pages["runningWork"]))
    }

    private func show(_ screen: PluginScreenViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1200)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    private func screen(_ root: AppRootEnvironment = makeTestAppRoot()) -> PluginScreenViewController {
        PluginScreenViewController(entry: Self.entry, page: "list", title: "", root: root)
    }

    /// Runs the page's passes and lays it out until `ready` holds and a row shows, unless the page is
    /// one `needsRows: false` says shows none (a folded section is only its header).
    @discardableResult
    private func settle(_ screen: PluginScreenViewController, needsRows: Bool = true, until ready: @escaping () -> Bool = { true }) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.setNeedsUpdateProperties()
            screen.updatePropertiesIfNeeded()
            screen.view.window?.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return (!needsRows || !screen.collectionView.visibleCells.isEmpty) && ready()
        }
    }

    private func id(_ section: String, _ row: String) -> String { "screen.\(Self.entry).list.\(section).\(row)" }

    private func views<T: UIView>(_ type: T.Type, _ identifier: String, in screen: PluginScreenViewController) -> [T] {
        screen.collectionView.visibleCells.flatMap { cell in
            ([cell] + Self.descendants(of: cell)).compactMap { $0 as? T }.filter { $0.accessibilityIdentifier == identifier }
        }
    }

    /// The shown cell that holds `view`.
    private func cell(holding view: UIView, in screen: PluginScreenViewController) -> UICollectionViewCell? {
        screen.collectionView.visibleCells.first { view.isDescendant(of: $0) }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func items(in section: String, of screen: PluginScreenViewController) -> [String] {
        screen.items(in: section)
    }

    private func header(_ section: String, of screen: PluginScreenViewController) -> ListHeaderCell? {
        headerView(section, of: screen) as? ListHeaderCell
    }

    private func headerView(_ section: String, of screen: PluginScreenViewController) -> UICollectionReusableView? {
        guard let index = screen.dataSource?.snapshot().sectionIdentifiers.firstIndex(of: section) else { return nil }
        screen.collectionView.layoutIfNeeded()
        return screen.collectionView.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: index)
        )
    }

    /// `view`'s leading edge in the list's coordinates.
    private func leading(_ view: UIView, in screen: PluginScreenViewController) -> CGFloat {
        view.convert(view.bounds, to: screen.collectionView).minX
    }

    /// Where the separator of the cell that holds `view` starts, in the list's coordinates.
    private func separatorStart(of view: UIView, in screen: PluginScreenViewController) -> CGFloat? {
        guard let cell = cell(holding: view, in: screen) as? UICollectionViewListCell else { return nil }
        return cell.convert(cell.separatorLayoutGuide.layoutFrame, to: screen.collectionView).minX
    }

    /// `ago` seconds before now, on a whole second: a count read from it at a whole second later
    /// is exact, with no fraction lost to the trip through milliseconds.
    private static func wholeSecond(ago: TimeInterval) -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - ago).rounded(.down))
    }


    @Test("a running item shows its count, its bar and its Stop; the tiles show their places")
    func runningItemDraws() async throws {
        let start = Self.wholeSecond(ago: 83)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: start)))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).isEmpty }

        let row = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        let cell = try #require(cell(holding: row, in: screen))
        screen.tickElapsed(at: start.addingTimeInterval(83))
        let count = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenElapsedLabel }.first)
        #expect(count.text == "1:23")
        #expect(row.accessibilityLabel == "npm test")
        #expect(row.accessibilityValue == "server · 214 of 512 files, Running, 1 minute, 23 seconds, 42%")
        let bar = try #require(Self.descendants(of: cell).compactMap { $0 as? PluginScreenProgressBar }.first)
        #expect(bar.progress == 0.42)

        // Stop: a small outlined button, red for its destructive action, its own element after
        // the row's; and the chevron that opens the output.
        let stop = try #require(views(UIButton.self, id("running", "job.test.action"), in: screen).first)
        #expect(stop.configuration?.title == "Stop" && stop.isEnabled)
        #expect(stop.tintColor == ThemeRuntimeState.currentPalette().ui.red)
        let chevron = try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first)
        #expect(chevron.accessibilityValue == "Collapsed")
        #expect(cell.accessibilityElements as? [UIView] == [row, stop, chevron])
        // The row's taps go to its own button where it sits, to the row elsewhere.
        #expect(cell.hitTest(stop.convert(CGPoint(x: stop.bounds.midX, y: stop.bounds.midY), to: cell), with: nil) === stop)
        #expect(cell.hitTest(CGPoint(x: 30, y: cell.bounds.midY), with: nil) === row)

        // The places as tiles, each a button under its own id.
        await settle(screen) { screen.collectionView.visibleCells.contains { $0.accessibilityIdentifier == self.id("output", "sim") } }
        let tiles = ["coverage", "log", "sim"].compactMap { tile in
            screen.collectionView.visibleCells.first { $0.accessibilityIdentifier == id("output", tile) }
        }
        #expect(tiles.count == 3)
        #expect(tiles.allSatisfy { $0 is PluginScreenTileCell && $0.accessibilityTraits.contains(.button) })
        #expect(tiles.first?.accessibilityLabel?.hasPrefix("Coverage") == true)
    }

    @Test("one clock per page: it runs while the page shows a count, and one tick moves every count")
    func onePageClock() async throws {
        let start = Self.wholeSecond(ago: 10)
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        // A page without a count has no clock.
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object(["kind": .string("item"), "id": .string("a"), "title": .string("idle")])]),
            ])]),
        ])))
        await settle(screen)
        #expect(!screen.isCounting)

        screen.receive(.value(watch: "w", value: try Self.runningWork(since: start)))
        await settle(screen) { screen.isCounting }
        #expect(screen.isCounting)
        let counts = screen.collectionView.visibleCells.flatMap { Self.descendants(of: $0) }.compactMap { $0 as? PluginScreenElapsedLabel }
        #expect(counts.count == 2)
        screen.tickElapsed(at: start.addingTimeInterval(3725))
        #expect(counts.map(\.text) == ["1:02:05", "1:02:05"])

        // Off screen, no clock.
        window.rootViewController = UIViewController()
        #expect(await waitForMainActorCondition { !screen.isCounting })
    }


    @Test("a section the server sends collapsed opens folded; its header folds it, and the page keeps the choice")
    func collapsedSectionFolds() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        let page = try Self.runningWork(since: Date())
        screen.receive(.value(watch: "w", value: page))
        await settle(screen)
        #expect(items(in: "finished", of: screen).isEmpty)
        let folded = try #require(header("finished", of: screen))
        #expect(folded.accessibilityIdentifier == "screen.\(Self.entry).list.finished")
        #expect(folded.accessibilityLabel == "Finished" && folded.accessibilityValue == "Collapsed")
        #expect(folded.accessibilityTraits.contains(.button))
        // A section the server leaves unfoldable keeps the plain heading every list has.
        let plain = try #require(headerView("running", of: screen))
        #expect(!(plain is ListHeaderCell))
        #expect(type(of: plain) == UICollectionViewListCell.self)

        #expect(folded.accessibilityActivate())
        await settle(screen) { self.items(in: "finished", of: screen) == ["job.lint"] }
        #expect(header("finished", of: screen)?.accessibilityValue == "Expanded")

        // The server sends the page again, still `collapsed`: the person's choice holds.
        screen.receive(.value(watch: "w", value: page))
        await settle(screen)
        #expect(items(in: "finished", of: screen) == ["job.lint"])

        #expect(header("finished", of: screen)?.accessibilityActivate() == true)
        await settle(screen) { self.items(in: "finished", of: screen).isEmpty }
    }


    /// A holding surface's controls that note each header they land in: put straight into one, or
    /// in a view a header then takes in.
    private final class TrackedControls: UIStackView {
        var holders: [ObjectIdentifier] = []

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            noteHeader()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            noteHeader()
        }

        private func noteHeader() {
            var view = superview
            while let current = view, !(current is UICollectionReusableView) { view = current.superview }
            if let header = view { holders.append(ObjectIdentifier(header)) }
        }
    }




    @Test("an item's detail opens in place under it, one step in, from its chevron")
    func detailOpensInPlace() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: try Self.runningWork(since: Date())))
        await settle(screen)
        #expect(items(in: "running", of: screen) == ["job.test", "job.dev"])

        try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first).sendActions(for: .primaryActionTriggered)
        await settle(screen) { self.items(in: "running", of: screen).count == 4 }
        #expect(items(in: "running", of: screen) == ["job.test", "job.test.output", "job.test.command", "job.dev"])
        let output = try #require(views(UICollectionViewListCell.self, id("running", "job.test.output"), in: screen).first)
        // The detail starts where its item's title does, and so do the lines between and after
        // it, so the next item reads as the parent's peer.
        let parentRow = try #require(views(UIButton.self, id("running", "job.test"), in: screen).first)
        let parentCell = try #require(cell(holding: parentRow, in: screen))
        let title = try #require(Self.descendants(of: parentCell).compactMap { $0 as? UILabel }.first { $0.text == "npm test" })
        let titleX = leading(title, in: screen)
        let tail = try #require(Self.descendants(of: output).compactMap { $0 as? UITextView }.first)
        #expect(abs(leading(tail, in: screen) - titleX) < 1, "\(leading(tail, in: screen)) vs \(titleX)")
        let command = try #require(views(UICollectionViewListCell.self, id("running", "job.test.command"), in: screen).first)
        let label = try #require(Self.descendants(of: command).compactMap { $0 as? UILabel }.first { $0.text == "Command" })
        #expect(abs(leading(label, in: screen) - titleX) < 1, "\(leading(label, in: screen)) vs \(titleX)")
        for detail in [output, command] {
            let start = try #require(separatorStart(of: detail, in: screen))
            #expect(abs(start - titleX) < 1, "separator at \(start) vs \(titleX)")
        }
        #expect(output.accessibilityLabel?.contains("tests/plugin-host.test.ts 14/52") == true)
        let mono = Self.descendants(of: output).compactMap { $0 as? UITextView }.first?.font
        #expect(mono?.fontName.lowercased().contains("mono") == true, "\(String(describing: mono))")
        #expect(views(UIButton.self, id("running", "job.test.detail"), in: screen).first?.accessibilityValue == "Expanded")

        try #require(views(UIButton.self, id("running", "job.test.detail"), in: screen).first).sendActions(for: .primaryActionTriggered)
        await settle(screen) { self.items(in: "running", of: screen).count == 2 }
    }

    /// The running-work page over a scripted stream: what the app sent (`frames`), and the watch.
    @MainActor
    private struct Live {
        let screen: PluginScreenViewController
        let window: UIWindow
        let stream: PluginScreenStream
        let socket: ScriptedScreenSocket
        let watchId: String
        let scope: TestURLProtocol.RouteScope

        var frames: [JSONValue] { socket.sent.compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } }
        var acts: [JSONValue] { frames.filter { $0.field("type") == .string("act") } }

        func end() async {
            stream.unwatch(watchId)
            _ = await scope.settle()
            scope.end()
            hideTestWindow(window)
        }
    }

    /// Opens the running-work page on a scripted stream and waits for its jobs to draw.
    private func live() async throws -> Live {
        // The tiles read their places over the page's server: none of them is there.
        let scope = TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil))
            return (Data(#"{"error":"Not found"}"#.utf8), response)
        }
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:running-work", apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: "sha256:running-work"))
        let factory = ScriptedScreenSocketFactory(pings: [])
        let screenURL = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                PluginScreenStream.Endpoint(
                    url: screenURL,
                    token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil,
                    tlsServerName: nil, tunnelRoute: .direct
                )
            },
            aiSharing: { AISharingGate(serverId: "sha256:running-work") },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        let screen = screen(root)
        let window = try show(screen)

        let socket = try await factory.socket(0)
        let frames = { socket.sent.compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } }
        #expect(await waitForMainActorCondition { frames().contains { $0.field("type") == .string("watch") } })
        let watch = try #require(frames().first { $0.field("type") == .string("watch") }?.field("watch"))
        guard case .string(let watchId) = watch else { throw CocoaError(.coderReadCorrupt) }
        let value = try JSONEncoder().encode(JSONValue.object([
            "type": .string("value"), "watch": watch, "value": try Self.runningWork(since: Date()),
        ]))
        socket.yield(String(decoding: value, as: UTF8.self))
        await settle(screen) { !self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).isEmpty }
        return Live(screen: screen, window: window, stream: stream, socket: socket, watchId: watchId, scope: scope)
    }

    /// The confirmation `screen` presents, once it is up; it confirms with `button`.
    private func confirm(_ button: String, on screen: PluginScreenViewController) async throws -> UIAlertController {
        var found: UIAlertController?
        #expect(await waitForMainActorCondition {
            found = screen.presentedViewController as? UIAlertController
            return found?.isBeingPresented == false
        })
        let alert = try #require(found)
        let confirm = try #require(alert.actions.first { $0.title == button })
        #expect(confirm.style == .destructive)
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = unsafeBitCast(try #require(confirm.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        handler(confirm)
        return alert
    }

    @Test("Stop asks first, then sends act for its row and action, with no values of the app's")
    func stopSendsActForItsRow() async throws {
        let live = try await live()
        let screen = live.screen

        try #require(views(UIButton.self, id("running", "job.test.action"), in: screen).first).sendActions(for: .primaryActionTriggered)
        let alert = try await confirm("Stop", on: screen)
        #expect(alert.title == "Stop npm test?" && alert.message == "Its output so far is kept.")

        #expect(await waitForMainActorCondition { !live.acts.isEmpty })
        let act = try #require(live.acts.first)
        let call = try #require(act.field("call"))
        #expect(act == .object([
            "type": .string("act"), "watch": .string(live.watchId), "call": call,
            "action": .string("stop"), "row": .string("job.test"),
            "sharing": .object(["providers": .array([])]),
        ]))
        guard case .string(let callId) = call else { throw CocoaError(.coderReadCorrupt) }
        // While it runs, the row's button is off.
        await settle(screen)
        #expect(views(UIButton.self, id("running", "job.test.action"), in: screen).first?.isEnabled == false)
        live.socket.yield(#"{"type":"result","call":"\#(callId)","ok":true}"#)
        await settle(screen) { self.views(UIButton.self, self.id("running", "job.test.action"), in: screen).first?.isEnabled == true }
        #expect(views(UIButton.self, id("running", "job.test.action"), in: screen).first?.isEnabled == true)
        await live.end()
    }

    @Test("the button that covers a row, and so takes a long press on it, carries the row's menu, except in Edit")
    func rowsButtonCarriesTheRowsMenu() async throws {
        let live = try await live()
        let screen = live.screen
        live.socket.yield(#"""
        {"type":"value","watch":"\#(live.watchId)","value":{"title":"Rows","edit":{"action":"reorder"},"sections":[
        {"id":"rows","header":"Rows","layout":"rows","reorderable":true,"rows":[
        {"kind":"item","id":"job","title":"Job","actions":[{"id":"again","title":"Run Again"},{"id":"stop","title":"Stop"}]},
        {"kind":"item","id":"place","title":"Place","actions":[{"id":"stop","title":"Stop"}],"menu":[{"id":"remove","title":"Remove"}]},
        {"kind":"item","id":"plain","title":"Plain"}]}]}}
        """#)
        func button(_ row: String) -> UIButton? { views(UIButton.self, id("rows", row), in: screen).first }
        func menu(_ row: String) throws -> [String] {
            let button = try #require(button(row))
            let middle = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: screen.collectionView)
            #expect(screen.collectionView.hitTest(middle, with: nil) === button)
            return button.isContextMenuInteractionEnabled ? button.menu?.children.map(\.title) ?? [] : []
        }
        await settle(screen) { button("plain") != nil }
        #expect(try menu("job") == ["Run Again", "Stop"])
        #expect(try menu("place") == ["Remove"], "its own menu, not its swipe")
        #expect(try menu("plain").isEmpty)

        screen.toggleEditing()
        await settle(screen) { button("job")?.menu == nil }
        #expect(try menu("job").isEmpty && menu("place").isEmpty)
        await live.end()
    }

    @Test("a gone tile opens and drags nothing: a tap asks in a centred alert with Cancel, then sends act for its row")
    func goneTileTapRunsItsAction() async throws {
        let live = try await live()
        let screen = live.screen
        // The test log's place is gone: its tap removes it, after asking.
        func marked(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(var fields):
                if fields["id"] == .string("log"), fields["kind"] == .string("item") {
                    fields["gone"] = .bool(true)
                    fields["action"] = .object([
                        "id": .string("forget"), "title": .string("Remove Pin"), "role": .string("destructive"),
                        "confirm": .object([
                            "title": .string("\u{201C}Test log\u{201D} isn\u{2019}t there anymore"),
                            "button": .string("Remove Pin"),
                        ]),
                    ])
                }
                return .object(fields.mapValues(marked))
            case .array(let items): return .array(items.map(marked))
            default: return value
            }
        }
        let value = try JSONEncoder().encode(JSONValue.object([
            "type": .string("value"), "watch": .string(live.watchId), "value": marked(try Self.runningWork(since: Date())),
        ]))
        live.socket.yield(String(decoding: value, as: UTF8.self))
        await settle(screen) {
            (screen.tileDrawing(of: "log")).map { if case .tile(let tile) = $0 { tile.isDimmed } else { false } } == true
        }
        let path = try #require(screen.indexPath(for: "log"))
        #expect(screen.dragItems(at: path).isEmpty)
        #expect(screen.paneEntry(of: try #require(screen.locate("log")?.row)) == nil)

        screen.select("log")
        let alert = try await confirm("Remove Pin", on: screen)
        #expect(alert.title == "\u{201C}Test log\u{201D} isn\u{2019}t there anymore")
        // An unexpected problem: a centred alert the person can cancel, never a popover over the tile.
        #expect(alert.preferredStyle == .alert)
        #expect(alert.popoverPresentationController?.sourceView == nil)
        #expect(alert.actions.contains { $0.style == .cancel })
        #expect(await waitForMainActorCondition { !live.acts.isEmpty })
        let act = try #require(live.acts.first)
        #expect(act.field("action") == .string("forget") && act.field("row") == .string("log") && act.field("values") == nil)
        await live.end()
    }




    @Test("a row that another cell draws under the same id is reloaded, not reconfigured")
    func rowChangesItsCell() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        func page(_ rows: [JSONValue]) -> JSONValue {
            .object(["title": .string("Jobs"), "sections": .array([.object(["id": .string("main"), "rows": .array(rows)])])])
        }
        let text = { (style: String) in
            JSONValue.object(["kind": .string("text"), "id": .string("x"), "text": .string("out"), "style": .string(style)])
        }
        let item = JSONValue.object(["kind": .string("item"), "id": .string("x"), "title": .string("job")])
        let other = JSONValue.object(["kind": .string("item"), "id": .string("y"), "title": .string("other")])
        func drawn() -> UICollectionViewCell? {
            screen.collectionView.layoutIfNeeded()
            return screen.dataSource?.indexPath(for: .item("x")).flatMap(screen.collectionView.cellForItem(at:))
        }
        // An item (a card), then a text row (a plain row), then a footnote alone in its section (a
        // note, a card again), then a footnote beside another row (a plain row), each in place.
        for (rows, card) in [([item], true), ([text("body")], false), ([text("footnote")], true), ([text("footnote"), other], false)] {
            screen.receive(.value(watch: "w", value: page(rows)))
            await settle(screen) {
                screen.dataSource?.snapshot().sectionIdentifiers.contains("main") == true && self.items(in: "main", of: screen).count == rows.count
            }
            let cell = try #require(drawn())
            #expect((cell is SidebarListCell) == card, "\(type(of: cell)) for \(rows)")
        }
    }

    @Test("a known row with a field it cannot read draws its text, with no control to act through")
    func unreadableFieldFailsClosed() async throws {
        let screen = screen()
        let window = try show(screen)
        defer { hideTestWindow(window) }
        screen.receive(.value(watch: "w", value: .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("main"),
                "rows": .array([.object([
                    "kind": .string("button"), "id": .string("wipe"), "title": .string("Wipe"), "action": .string("wipe"),
                    "role": .string("destructive"), "confirm": .string("Sure?"), "fallback": .string("Wipe (update Oppi)"),
                ])]),
            ])]),
        ])))
        await settle(screen)
        let row = try #require(views(UICollectionViewListCell.self, id("main", "wipe"), in: screen).first)
        #expect(row.accessibilityLabel == "Wipe (update Oppi)")
        #expect(Self.descendants(of: row).compactMap { $0 as? UIControl }.isEmpty)
    }
}

private extension JSONValue {
    func field(_ name: String) -> JSONValue? {
        if case .object(let fields) = self { return fields[name] }
        return nil
    }
}
