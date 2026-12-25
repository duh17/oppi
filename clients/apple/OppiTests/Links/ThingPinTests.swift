import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A server's thing as a pin: its row among the pinned chats of All Sessions, Pin on its own screen and on
/// its link, over a made-up server that pins chats and things.
@Suite("Pinned things", .serialized)
@MainActor
struct ThingPinTests {
    /// This run knows of the thing only its id, as after a relaunch.
    @Test func aPinnedThingStandsAmongTheChatsAndSaysItsNameOnlyWhileItsLockIsOpen() async throws {
        let rig = try await Rig(pins: [
            Rig.pin("s-1", kind: "session"), Rig.pin("plan"), Rig.pin("s-2", kind: "session"), Rig.pin("old", status: "missing"),
        ])
        defer { rig.end() }
        rig.answers["GET /things/plan"] = #"{"id":"plan","type":"Board","home":{"session":null,"workspace":"p-1"}}"#
        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        let locks = ScopedLockService.shared
        locks.lock(.workspace(serverId: rig.serverId, workspaceId: "p-1"))
        rig.showShell()

        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Item, Locked", "chat s-2", "Item, Not found"] }, "\(rig.pinnedRows)")
        #expect(await eventually { rig.asked.contains("GET /things/plan") })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { !rig.places.watched.contains("oppi.item/plan") }, "asked for the name behind the lock")

        // What a device authentication records.
        let lock = ThingHomes.shared.lockTarget("plan", on: rig.serverId)
        #expect(lock.scope == .workspace(serverId: rig.serverId, workspaceId: "p-1"))
        locks.noteCreated(lock)
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Harvest plan, Board", "chat s-2", "Item, Not found"] }, "\(rig.pinnedRows)")

        try rig.tap("plan")
        #expect(await eventually { rig.opened == PaneStackEntry(serverId: rig.serverId, route: .thing("plan")) })

        rig.root.navigation.mainPaneRoute = PaneStack(place: .allSessions)
        locks.forgetServer(rig.serverId)
        locks.lock(.workspace(serverId: rig.serverId, workspaceId: "p-1"))
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Item, Locked", "chat s-2", "Item, Not found"] }, "\(rig.pinnedRows)")
    }

    /// The server gives a pin another `rev` for a rename and a move, and says neither.
    @Test func anOpenListFollowsARenameAndHidesTheNameAsTheThingMovesIntoALockedProject() async throws {
        let rig = try await Rig(pins: [Rig.pin("s-1", kind: "session"), Rig.pin("plan", rev: "1")])
        defer { rig.end() }
        func home(_ project: String) -> String { #"{"id":"plan","type":"Board","home":{"session":null,"workspace":"\#(project)"}}"# }
        rig.answers["GET /things/plan"] = home("p-1")
        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        ScopedLockService.shared.lock(.workspace(serverId: rig.serverId, workspaceId: "p-2"))
        rig.showShell()
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Harvest plan, Board"] }, "\(rig.pinnedRows)")

        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Autumn plan","show":"elsewhere"}"#)
        rig.pinsChanged([Rig.pin("s-1", kind: "session"), Rig.pin("plan", rev: "2")])
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Autumn plan, Board"] }, "\(rig.pinnedRows)")

        // Another order alone, and a new connection: the name stays though the server doesn't say where it lives.
        rig.things.close()
        rig.pinsChanged([Rig.pin("plan", rev: "2"), Rig.pin("s-1", kind: "session")])
        #expect(await eventually { rig.pinnedRows.last == "chat s-1" }, "\(rig.pinnedRows)")
        rig.connection.handleAppEvent(.connected(serverTime: 0, snapshotRequired: true))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { rig.pinnedRows == ["Autumn plan, Board", "chat s-1"] }, "\(rig.pinnedRows)")
        rig.things.open()

        // Its server is slow to say where it is now: the name doesn't wait for that.
        rig.answers["GET /things/plan"] = home("p-2")
        rig.things.close()
        rig.pinsChanged([Rig.pin("s-1", kind: "session"), Rig.pin("plan", rev: "3")])
        #expect(await eventually { rig.pinnedRows.last?.hasPrefix("Item") == true }, "\(rig.pinnedRows)")
        rig.things.open()
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Item, Locked"] }, "\(rig.pinnedRows)")

        // Out of there again, and no news of it but the new connection's.
        rig.answers["GET /things/plan"] = home("p-1")
        rig.connection.handleAppEvent(.connected(serverTime: 0, snapshotRequired: true))
        #expect(await eventually { rig.pinnedRows == ["chat s-1", "Autumn plan, Board"] }, "\(rig.pinnedRows)")
    }

    @Test func aThingsScreenPinsAndUnpinsItWhateverDrawsItWhereTheServerPinsThings() async throws {
        let rig = try await Rig(pins: [])
        defer { rig.end() }
        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        let screen = ServerItemViewController(itemId: "plan", title: "Plan", in: ServerPlaceNavTarget(serverId: rig.serverId, placeId: "p-1"), root: rig.root)
        rig.show(screen)
        func item() -> UIBarButtonItem? { screen.navigationItem.pinnedTrailingGroup?.barButtonItems.first }
        #expect(await eventually { item()?.accessibilityIdentifier == "serverItem.pin" })
        try tap(#require(item()))
        #expect(await eventually { item()?.accessibilityIdentifier == "serverItem.unpin" })
        #expect(rig.asked.contains { $0.hasPrefix("POST /pins?draws=thing ") && $0.contains(#""kind":"thing""#) && $0.contains(#""id":"plan""#) }, "\(rig.asked)")
        try tap(#require(item()))
        #expect(await eventually { item()?.accessibilityIdentifier == "serverItem.pin" })

        // A text's reader has a bar of its own, and Pin in its … menu.
        func readerMenu() -> [UIMenuElement]? { (screen.content as? FileViewerViewController)?.reader?.readerBar.documentActions }
        rig.answers["GET /items/plan/content"] = "# Plan"
        try rig.places.set(ServerPlaces.itemEntry, "plan", ##"{"title":"Plan","show":"file","name":"Plan.md","rev":"1","bytes":6}"##)
        #expect(await eventually { readerMenu()?.isEmpty == false })

        rig.connection.serverCapabilities?.pins = .init(version: 0, targets: ["session"])
        #expect(await eventually { readerMenu()?.isEmpty == true })
        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        #expect(await eventually { screen.content == nil && screen.title == "Harvest plan" })
        #expect(item() == nil)
    }

    /// The page says so, and nothing else: not its id, and not what draws it.
    @Test func aThingWhosePageSaysItCannotBePinnedOffersNoPin() async throws {
        let rig = try await Rig(pins: [])
        defer { rig.end() }
        rig.answers["GET /items/plan/content"] = "# Plan"
        func file(_ title: String, _ more: String = "") -> String { ##"{"title":"\##(title)","show":"file","name":"Plan.md","rev":"1","bytes":6\##(more)}"## }
        try rig.places.set(ServerPlaces.itemEntry, "plan", file("House rules", #","pinnable":false"#))
        let screen = ServerItemViewController(itemId: "plan", title: "Plan", in: ServerPlaceNavTarget(serverId: rig.serverId, placeId: "p-1"), root: rig.root)
        rig.show(screen)
        func item() -> UIBarButtonItem? { screen.navigationItem.pinnedTrailingGroup?.barButtonItems.first }
        func readerMenu() -> [UIMenuElement]? { (screen.content as? FileViewerViewController)?.reader?.readerBar.documentActions }
        #expect(await eventually { readerMenu() != nil })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { readerMenu()?.isEmpty == true && item() == nil }, "the reader's menu or the bar offers Pin")

        // The same file, by a page that doesn't say it, as an older server's: Pin as ever, and gone again.
        try rig.places.set(ServerPlaces.itemEntry, "plan", file("Plan"))
        #expect(await eventually { readerMenu()?.isEmpty == false && item() != nil })
        try rig.places.set(ServerPlaces.itemEntry, "plan", file("House rules", #","pinnable":false"#))
        #expect(await eventually { readerMenu()?.isEmpty == true && item() == nil })

        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Keys","show":"elsewhere","pinnable":false}"#)
        #expect(await eventually { screen.content == nil && screen.title == "Keys" })
        #expect(item() == nil)

        try rig.places.set(ServerPlaces.itemEntry, "text.p-1.rules", #"{"title":"Rules","show":"elsewhere"}"#)
        let older = ServerItemViewController(itemId: "text.p-1.rules", title: "Rules", in: ServerPlaceNavTarget(serverId: rig.serverId, placeId: "p-1"), root: rig.root)
        rig.show(older)
        #expect(await eventually { older.navigationItem.pinnedTrailingGroup?.barButtonItems.first?.accessibilityIdentifier == "serverItem.pin" })
    }

    @Test func aThingsLinkPinsItAndAProjectsOffersNoPinWhereTheServerPinsNoPlaces() async throws {
        let rig = try await Rig(pins: [])
        defer { rig.end() }
        rig.answers["GET /things/plan"] = #"{"id":"plan","type":"Board","home":{"session":null,"workspace":null}}"#
        rig.answers["POST /links/resolve"] = #"{"link":"oppi://thing/plan?server=\#(rig.serverId)"}"#
        rig.connection.serverCapabilities?.things = .init(version: 1, origins: ["https://orchard.test:7749"])
        let text = UITextView()
        rig.show(UIViewController()).view.addSubview(text)

        let link = AppOpenRequest(url: try #require(URL(string: "oppi://thing/plan?server=\(rig.serverId)")), origin: .link)
        let address = AppOpenRequest(url: try #require(URL(string: "https://orchard.test:7749/at/w/p-1/t/plan")), origin: .link)
        for request in [link, address] {
            #expect(MarkdownLinkInteractionSupport.linkItems(for: request, textView: text).contains { $0 is UIDeferredMenuElement })
            let place = try #require(await LinkPinMenu.place(for: request, opener: rig.root.opener))
            #expect(place.route == .thing("plan") && place.serverId == rig.serverId)
            #expect(await LinkPinMenu.toggle(for: request, in: text)?.identifier == "link.menu.pin")
        }

        // What a pane's own menu asks too.
        let project = PaneRoute.sessions(workspace: "p-1")
        #expect(project.isPinnable && PaneEntries.pins(for: project, on: rig.serverId, coordinator: rig.root.coordinator) == nil)
        let projectLink = AppOpenRequest(url: try #require(URL(string: "oppi://sessions?workspace=p-1&server=\(rig.serverId)")), origin: .link)
        #expect(await LinkPinMenu.item(for: projectLink, in: text) == nil)
    }

    @Test func aNameAskedForWhileThePairingIsRefusedKeepsNoLaterOneWaiting() async throws {
        let rig = try await Rig(pins: [Rig.pin("plan", rev: "1")])
        defer { rig.end() }
        rig.answers["GET /things/plan"] = #"{"id":"plan","type":"Board","home":{"session":null,"workspace":null}}"#
        try rig.places.set(ServerPlaces.itemEntry, "plan", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        func shown() -> ThingNames.Shown { ThingNames.shared.shown("plan", on: rig.connection) }
        rig.connection.setDevicePairingForTesting(.rejected)
        #expect(await eventually { shown().kind == "Board" })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { shown().name == nil })

        rig.connection.setDevicePairingForTesting(.paired)
        ThingNames.shared.refresh()
        #expect(await eventually { shown().name == "Harvest plan" })
    }

    /// Its sender's words for it are its name too.
    @Test func aTileOfAThingBehindALockSaysNoName() async throws {
        let rig = try await Rig(pins: [])
        defer { rig.end() }
        let tile = PlaceTile(id: "t", link: "oppi://thing/shelf", title: "Oak shelf", subtitle: "For the hall")
        let route = try #require(tile.route)
        #expect(PinKind(route) != nil)
        func place() -> PinTilePlace { tile.place(route: route, preview: nil, serverID: rig.serverId, connection: rig.connection) }
        #expect(place().title == "Oak shelf" && place().detail == "For the hall" && place().keepsDetail)
        ScopedLockService.shared.lock(.workspace(serverId: rig.serverId, workspaceId: "p-1"))
        #expect(place().title == "Item" && place().detail == nil && !place().keepsDetail, "whose lock holds it isn't known yet")
    }

    private func tap(_ item: UIBarButtonItem) throws {
        let action = try #require(item.primaryAction)
        action.performWithSender(item, target: nil)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }
}

// MARK: - Fixture

/// One paired server with places, whose `/pins` keeps what is posted and drops what a `PUT` leaves out.
@MainActor
private final class Rig {
    let serverId = "sha256:thing-pins-\(UUID().uuidString)"
    let root: AppRootEnvironment
    let connection: ServerConnection
    let places: ScriptedPlaces
    private let scope: TestURLProtocol.RouteScope
    private var window: UIWindow?
    private var shell: WorkspaceShellController?

    private struct State {
        var answers: [String: String] = [:]
        var asked: [String] = []
        var pins: [String]
        var revision = 1
    }
    private let state: OSAllocatedUnfairLock<State>
    /// Closed, the server takes its time to say where a thing lives.
    let things = TestURLProtocol.Gate(isOpen: true)

    /// Bodies by "<method> <path>".
    var answers: [String: String] {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }
    /// The pins are these now, by a change on the computer.
    func pinsChanged(_ pins: [String]) {
        let revision = state.withLock { state in
            state.pins = pins
            state.revision += 1
            return state.revision
        }
        connection.handleAppEvent(.pinsChanged(revision: revision, emittedAt: 0))
    }

    /// What was asked about things and pins; a write with its body.
    var asked: [String] { state.withLock { $0.asked } }

    nonisolated static func pin(_ id: String, kind: String = "thing", status: String = "ok", rev: String? = nil) -> String {
        let rev = rev.map { #","rev":"\#($0)""# } ?? ""
        return #"{"id":"\#(id)","target":{"kind":"\#(kind)","id":"\#(id)"},"createdAt":1,"status":"\#(status)"\#(rev)}"#
    }

    init(pins: [String]) async throws {
        let state = OSAllocatedUnfairLock(initialState: State(pins: pins))
        self.state = state
        scope = TestURLProtocol.routeScope { [things] request in
            if request.url?.path.hasPrefix("/things/") == true { try things.pass() }
            let answer = state.withLock { Self.answer(request, state: &$0) }
            return try mockJSONResponse(status: answer == nil ? 404 : 200, json: answer ?? "{}", for: request)
        }
        let client = makeTestURLProtocolClient(host: "orchard.test")
        root = try await makeTestAppRoot(readyServers: [TestReadyServer(id: serverId, name: "Orchard", host: "orchard.test", client: client)])
        connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting(pinTargets: ["session", "thing"])
        connection.serverCapabilities?.things = .init(version: 1, origins: [])
        places = ScriptedPlaces(on: connection)
        connection.sessionStore.upsert(makeTestSession(id: "s-1", workspaceId: "p-1", name: "chat s-1", status: .ready))
        connection.sessionStore.upsert(makeTestSession(id: "s-2", workspaceId: "p-2", name: "chat s-2", status: .ready))
        await connection.pins.refresh(api: client)
        root.opener.sceneDidBecomeActive()
        root.opener.launchDidFinish()
    }

    nonisolated private static func answer(_ request: URLRequest, state: inout State) -> String? {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        guard path == "/pins" else {
            if path.hasPrefix("/things/") { state.asked.append("\(method) \(path)") }
            return state.answers["\(method) \(path)"]
        }
        let sent = body(request)
        state.asked.append("\(method) \(path)?\(request.url?.query() ?? "") \(String(decoding: sent, as: UTF8.self))")
        let json = (try? JSONSerialization.jsonObject(with: sent)) as? [String: Any]
        var added = ""
        if let id = (json?["target"] as? [String: Any])?["id"] as? String {
            state.pins.append(pin(id))
            added = #","pinId":"\#(id)""#
            state.revision += 1
        } else if let kept = json?["pins"] as? [[String: Any]] {
            let ids = kept.compactMap { $0["id"] as? String }
            state.pins.removeAll { pin in !ids.contains { pin.hasPrefix(#"{"id":"\#($0)""#) } }
            state.revision += 1
        }
        return #"{"revision":\#(state.revision),"pins":[\#(state.pins.joined(separator: ","))]\#(added)}"#
    }

    nonisolated private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    @discardableResult
    func show(_ screen: UIViewController) -> UIViewController {
        mount(UINavigationController(rootViewController: screen))
        return screen
    }

    /// The app's own shell on a phone.
    func showShell() {
        root.navigation.panes.preferences = testDefaults(suite: "ThingPinTests-\(UUID().uuidString)")
        let shell = WorkspaceShellController(root: root)
        self.shell = shell
        mount(shell)
    }

    private func mount(_ controller: UIViewController) {
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.traitOverrides.horizontalSizeClass = .compact
        window.traitOverrides.appRootEnvironment = root
        root.navigation.window = window
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        self.window = window
    }

    private var list: UICollectionView? {
        shell.flatMap { first(SessionInboxViewController.self, in: $0) }.flatMap { inbox in
            inbox.updatePropertiesIfNeeded()
            inbox.view.layoutIfNeeded()
            return timelineAllViews(in: inbox.view).compactMap { $0 as? UICollectionView }
                .first { $0.accessibilityIdentifier == "workspace.sessionList" }
        }
    }

    private var cells: [(path: IndexPath, cell: UICollectionViewListCell)] {
        guard let list else { return [] }
        list.layoutIfNeeded()
        return list.indexPathsForVisibleItems.sorted().compactMap { path in
            (list.cellForItem(at: path) as? UICollectionViewListCell).map { (path, $0) }
        }
    }

    /// The Pinned rows, top to bottom: a chat's title, or what a thing's row says.
    var pinnedRows: [String] {
        cells.compactMap { _, cell in
            if let chat = (cell.contentConfiguration as? SessionListEntryConfiguration)?.row { return chat.layout == .pinned ? chat.entry.session.displayTitle : nil }
            return cell.accessibilityIdentifier?.hasPrefix("workspace.sessionList.pin.") == true ? cell.accessibilityLabel : nil
        }
    }

    func tap(_ thing: String) throws {
        let list = try #require(list)
        let path = try #require(cells.first { $0.cell.accessibilityIdentifier == "workspace.sessionList.pin.thing:\(thing)" }?.path)
        #expect(list.delegate?.collectionView?(list, shouldHighlightItemAt: path) == true)
        list.delegate?.collectionView?(list, didSelectItemAt: path)
    }

    /// The last screen on the main pane's stack, as an entry.
    var opened: PaneStackEntry? {
        if case .entry(let entry)? = root.navigation.workspaceStackRouteElements.last { entry } else { nil }
    }

    private func first<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
        (controller as? T) ?? controller.children.lazy.compactMap { self.first(type, in: $0) }.first
    }

    func end() {
        if let window {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        ScopedLockService.shared.forgetServer(serverId)
        scope.end()
    }
}
