import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// `oppi://thing/<id>`, a chat's `at=` and a server's own web addresses, from the request to what opens,
/// over two made-up servers.
@Suite("Links to a server's things", .serialized)
@MainActor
struct ThingLinkTests {
    // MARK: - Lock first

    enum Home: CaseIterable {
        case chat, project, neither

        var json: String {
            switch self {
            case .chat: #"{"session":"s-1","workspace":"p-1"}"#
            case .project: #"{"session":null,"workspace":"p-1"}"#
            case .neither: #"{"session":null,"workspace":null}"#
            }
        }

        var scope: ScopedLockScope {
            switch self {
            case .chat: .session(serverId: ThingRig.orchard, sessionId: "s-1")
            case .project: .workspace(serverId: ThingRig.orchard, workspaceId: "p-1")
            case .neither: .server(serverId: ThingRig.orchard)
            }
        }
    }

    /// The entry is what a relaunch restores: all this run knows of the thing is its id.
    @Test(arguments: Home.allCases)
    func aThingShowsNoNameBeforeTheLockOfItsHomeAllows(home: Home) async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let id = "lock-\(home)"
        rig.answers["orchard GET /things/\(id)"] = ThingRig.thing(id, type: "Board", home: home.json)
        try rig.places.set(ServerPlaces.itemEntry, id, #"{"title":"Harvest plan","show":"elsewhere"}"#)
        let locks = ScopedLockService.shared
        locks.lock(home.scope)
        let entry = PaneStackEntry(serverId: ThingRig.orchard, route: .thing(id))
        #expect(locks.isLocked(PaneEntries.lockTarget(entry)), "a thing whose home is unknown counts as locked")

        let screen = try #require(rig.restored(entry) as? ServerItemViewController)
        let window = rig.show(screen)
        defer { hideTestWindow(window) }
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(PaneEntries.lockTarget(entry).scope == home.scope)
        #expect((screen.content as? ScopedLockCoverViewController)?.coverTitle == "Item")
        #expect(screen.navigationItem.title == "Item")
        #expect(rig.places.watched.isEmpty, "the name was asked for behind the lock: \(rig.places.watched)")

        // What a device authentication records.
        locks.noteCreated(PaneEntries.lockTarget(entry))
        #expect(await eventually { screen.navigationItem.title == "Harvest plan" })

        locks.forgetServer(ThingRig.orchard)
        locks.lock(home.scope)
        #expect(await eventually { screen.content is ScopedLockCoverViewController && screen.navigationItem.title == "Item" })
    }

    /// Its title is what the Back menu of the screen above says.
    @Test func aThingBehindAnotherScreenLosesItsNameAsItsLockCloses() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/covered"] = ThingRig.thing("covered", home: Home.project.json)
        try rig.places.set(ServerPlaces.itemEntry, "covered", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        let screen = try #require(rig.restored(PaneStackEntry(serverId: ThingRig.orchard, route: .thing("covered"))) as? ServerItemViewController)
        let window = rig.show(screen)
        defer { hideTestWindow(window) }
        #expect(await eventually { screen.navigationItem.title == "Harvest plan" })
        screen.navigationController?.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { screen.viewIfLoaded?.window == nil })

        ScopedLockService.shared.lock(Home.project.scope)
        #expect(await eventually { screen.navigationItem.title == "Item" && screen.title == "Item" })
    }

    @Test func aThingComesBackAfterARelaunchAndOneOfAServerNoLongerPairedSaysSo() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let id = try #require(PaneID("leaf-1"))
        func archived(_ entry: PaneStackEntry) throws -> PaneStackEntry? {
            let leaf = PaneLeaf(id: id, name: nil, stack: [entry], attachedTo: nil, origin: .split)
            let saved = try #require(PaneLayoutArchive(restorable: PaneLayout(single: leaf)))
            return PaneLayoutArchive.decode(try saved.encoded())?.layout.leaf(id)?.stack.last
        }
        let entry = PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board"))
        #expect(try archived(entry) == entry)
        let gone = PaneStackEntry(serverId: "sha256:unpaired", route: .thing("board"))
        let state = try #require(rig.restored(gone) as? PaneLeafStateViewController)
        #expect(PaneEntries.state(of: state.entry, coordinator: rig.root.coordinator) == .missing(.server))
    }

    /// A pin, a relaunch and the pane's menu go by the route: it names the thing the page shows now.
    @Test func aScreenWhosePageMovedToAnotherThingKeepsItsPlaceUnderTheNewRoute() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let (board, deep) = (PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board")), PaneStackEntry(serverId: ThingRig.orchard, route: .thing("deep")))
        let stack = ShellNavigationController(root: rig.root)
        var moves: [PaneStackEntry] = []
        stack.onEntryMoved = { old, now, _ in moves += [old, now] }
        stack.setRoutes([.allSessions, .entry(board)])
        let screen = try #require(stack.topViewController as? ServerItemViewController)
        stack.follow(screen, to: deep)
        #expect(moves == [board, deep])
        stack.setRoutes([.allSessions, .entry(deep)])
        #expect(stack.topViewController === screen)

    }

    /// The board, a chat, and the board again: the one on top moved.
    @Test func theSameThingTwiceInAStackMovesOnlyWhereItMoved() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let (board, deep) = (PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board")), PaneStackEntry(serverId: ThingRig.orchard, route: .thing("deep")))
        let chat = WorkspaceStackRouteElement.entry(PaneStackEntry(serverId: ThingRig.orchard, route: .session("s-1")))
        let navigation = rig.root.navigation
        let stack = ShellNavigationController(root: rig.root)
        stack.onEntryMoved = { navigation.moveEntry($0, to: $1, under: $2) }
        navigation.mainPaneRoute = PaneStack(place: .allSessions, stack: [.entry(board), chat, .entry(board)])
        stack.setRoutes(navigation.mainPaneRoute.routes(split: false))
        let screens = stack.viewControllers
        #expect(screens.count == 4)

        stack.follow(try #require(screens.last), to: deep)
        #expect(navigation.mainPaneRoute.stack == [.entry(board), chat, .entry(deep)])
        stack.follow(screens[1], to: deep)
        #expect(navigation.mainPaneRoute.stack == [.entry(deep), chat, .entry(deep)])
        stack.setRoutes(navigation.mainPaneRoute.routes(split: false))
        #expect(stack.viewControllers == screens)
    }

    // MARK: - Which server

    @Test func theNamedServerThenTheLinksOwnIsAskedAndNoOther() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board")
        rig.answers["greenhouse GET /things/board"] = ThingRig.thing("board")

        try rig.follow("oppi://thing/board?server=\(ThingRig.greenhouse)", source: ThingRig.orchard)
        await rig.settle()
        #expect(rig.asked == ["greenhouse GET /things/board"])
        #expect(rig.opened == PaneStackEntry(serverId: ThingRig.greenhouse, route: .thing("board")))

        // Its own server does not have it: no other is guessed.
        rig.reset()
        rig.answers["orchard GET /things/board"] = nil
        try rig.follow("oppi://thing/board", source: ThingRig.orchard)
        await rig.settle()
        #expect(rig.asked == ["orchard GET /things/board"])
        #expect(rig.opened == nil)
        #expect(rig.toast == ServerPlaceWords.thingNotThere)

        rig.reset()
        try rig.follow("oppi://thing/board?server=sha256:unpaired", source: ThingRig.orchard)
        await rig.settle()
        #expect(rig.asked.isEmpty && rig.opened == nil)
        #expect(rig.toast?.contains("isn\u{2019}t paired") == true)
    }

    @Test func aLinkWithoutAServerOpensWhereExactlyOneKnowsIt() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["greenhouse GET /things/board"] = ThingRig.thing("board")
        try rig.follow("oppi://thing/board", source: nil)
        await rig.settle()
        #expect(rig.opened == PaneStackEntry(serverId: ThingRig.greenhouse, route: .thing("board")))

        // Only one that has places can be too old for a link to a thing in them.
        for id in [ThingRig.orchard, ThingRig.greenhouse] { rig.root.coordinator.connection(for: id)?.serverCapabilities?.things = nil }
        #expect(await rig.root.coordinator.lookupThing("board", on: ThingRig.orchard) == .older)
        #expect(await rig.root.coordinator.lookupThing("board", on: ThingRig.greenhouse) == .notFound)

        let thing = ServerThing(id: "board", type: "Board", home: .init(session: nil, workspace: nil))
        func reason(_ answers: [String: ThingLookup]) -> AppOpener.ThingNotFound? {
            if case .failure(let reason) = AppOpener.theOne(of: answers, first: "a") { reason } else { nil }
        }
        #expect(reason(["a": .found(thing), "b": .found(thing)]) == .ambiguous)
        #expect(reason(["a": .found(thing), "b": .unreachable]) == nil)
        #expect(reason(["a": .notFound, "b": .unreachable]) == .unreachable(serverId: "b"))
        #expect(reason(["a": .notFound, "b": .older]) == .older(serverId: "b"))
        #expect(reason(["a": .notFound, "b": .notFound]) == .notThere)
    }

    // MARK: - From outside

    @Test func theSameLinkTwentyTimesFromOutsideMakesOneQuestionAndOnlyItsAnswerOpens() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board", type: "Board")
        rig.answers["orchard GET /things/note"] = ThingRig.thing("note", type: "Document")
        let question = rig.opener.outsideQuestion
        let board = "oppi://thing/board?server=\(ThingRig.orchard)"

        for _ in 0..<20 { try rig.followFromOutside(board) }
        #expect(await eventually { question.asked?.title == "Open Board on Orchard (orchard.test)?" })
        let first = try #require(question.asked?.id)
        for _ in 0..<20 { try rig.followFromOutside(board) }
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { question.asked?.id == first })
        #expect(rig.asked == ["orchard GET /things/board"])
        #expect(rig.opened == nil)

        // Another link takes its place, and a late answer to the first opens nothing.
        try rig.followFromOutside("oppi://thing/note?server=\(ThingRig.orchard)")
        #expect(await eventually { question.asked?.title == "Open Document on Orchard (orchard.test)?" })
        question.answer(first, opens: true)
        question.answer(try #require(question.asked?.id), opens: false)
        await rig.settle()
        #expect(question.asked == nil && rig.opened == nil)

        // Refused is not refused for ever.
        try rig.followFromOutside(board)
        #expect(await eventually { question.asked != nil })
        question.answer(try #require(question.asked?.id), opens: true)
        await rig.settle()
        #expect(rig.opened == PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board")))
    }

    @Test func theQuestionNamesNoKindBehindALockAndOnlyALinkFromOutsideAsks() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board", home: Home.project.json)
        ScopedLockService.shared.lock(Home.project.scope)
        let question = rig.opener.outsideQuestion
        try rig.followFromOutside("oppi://thing/board?server=\(ThingRig.orchard)")
        #expect(await eventually { question.asked?.title == "Open Item on Orchard (orchard.test)?" })
        question.answer(try #require(question.asked?.id), opens: false)
        await rig.settle()

        // A page in the app's browser is outside too.
        let page = try AppOpenRequest(url: #require(URL(string: "oppi://thing/board?server=\(ThingRig.orchard)")), origin: .link).fromOutside()
        rig.opener.follow(page)
        #expect(await eventually { question.asked != nil })
        question.answer(try #require(question.asked?.id), opens: false)
        await rig.settle()
        #expect(rig.opened == nil)

        // A notification of the app's own.
        rig.opener.follow(.thing(ThingOpen(serverId: ThingRig.orchard, thingId: "board")), from: .external)
        await rig.settle()
        #expect(question.asked == nil)
        #expect(rig.opened == PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board")))
    }

    /// Two servers may have one name, so the question also says where the server is.
    @Test func theQuestionNamesTheHostOfAServerWithAChosenName() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board")
        let store = rig.root.coordinator.serverStore
        store.replaceServersForPreview(store.servers.map {
            var server = $0
            server.choose(name: "Greenhouse")
            return server
        })
        let question = rig.opener.outsideQuestion
        try rig.followFromOutside("oppi://thing/board?server=\(ThingRig.orchard)")
        #expect(await eventually { question.asked?.title == "Open Board on Greenhouse (orchard.test)?" })
        question.answer(try #require(question.asked?.id), opens: false)
        await rig.settle()
    }

    @Test func theQuestionIsOneAlertWhoseOpenAnswersIt() async throws {
        let app = OppiApp()
        let window = makeSceneWindow()
        let front = AppRootViewController(app: app)
        window.rootViewController = front
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let question = app.root.opener.outsideQuestion
        let answer = Task { await question.ask("Open Board on Orchard?") }
        func alert() -> UIAlertController? { Router.topPresenter(from: front) as? UIAlertController }
        #expect(await eventually { alert()?.title == "Open Board on Orchard?" })
        let shown = try #require(alert())
        question.remind()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { alert() === shown })
        try await tapAlertAction("outsideLink.open", on: shown)
        #expect(await answer.value)
        #expect(await eventually { alert() == nil })
    }

    /// The root's own property passes stop there.
    @Test func theQuestionShowsOverAFullScreenModal() async throws {
        let app = OppiApp()
        let window = makeSceneWindow()
        let front = AppRootViewController(app: app)
        window.rootViewController = front
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let modal = UIViewController()
        Router.present(modal, presentation: .fullScreen.inNavigation(), from: front, theme: app.root.themeStore)
        #expect(await eventually { front.view.window == nil && modal.navigationController?.isBeingPresented == false })

        let question = app.root.opener.outsideQuestion
        let answer = Task { await question.ask("Open Board on Orchard?") }
        func alert() -> UIAlertController? { Router.topPresenter(from: modal) as? UIAlertController }
        #expect(await eventually { alert()?.title == "Open Board on Orchard?" })
        try await tapAlertAction("outsideLink.open", on: #require(alert()))
        #expect(await answer.value)
    }

    // MARK: - A server's own web addresses

    @Test func anOriginBelongsToTheOneServerThatClaimsItOrToTheServerOfTheText() throws {
        let claims = [
            "a": ["https://orchard.example:8443", "http://127.0.0.1:8800", "https://shared.example"],
            "b": ["http://greenhouse.example", "http://127.0.0.1:8800", "https://shared.example"],
        ]
        func owner(_ address: String, source: String? = nil) throws -> String? {
            WebOrigin.owner(of: try #require(URL(string: address)), claims: claims, source: source)
        }
        #expect(try owner("https://orchard.example:8443/at/w/p/t/x") == "a")
        #expect(try owner("HTTPS://Orchard.example:8443/", source: "b") == "a")
        #expect(try owner("http://greenhouse.example:80/w") == "b")
        for lookalike in [
            "http://orchard.example:8443/", "https://orchard.example/", "https://orchard.example:8444/", "https://orchard.example.evil.example:8443/",
            "https://orchard.example:8443@evil.example/", "https://ann@orchard.example:8443/", "ftp://greenhouse.example/",
        ] {
            #expect(try owner(lookalike) == nil, "\(lookalike)")
        }
        // Claimed twice, or loopback: only in the text of a server that claims it.
        for address in ["https://shared.example/w", "http://127.0.0.1:8800/w"] {
            #expect(try owner(address) == nil && owner(address, source: "c") == nil, "\(address)")
            #expect(try owner(address, source: "a") == "a" && owner(address, source: "b") == "b", "\(address)")
        }
        #expect(try WebOrigin.owner(of: #require(URL(string: "http://localhost:8799/")), claims: ["a": ["http://localhost:8799"]], source: nil) == nil)
    }

    @Test func aServersOwnAddressOpensWhatItsServerSaysAndARefusedOneTheWebPage() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board")
        let address = try #require(URL(string: "https://orchard.test:7749/at/w/p-1/t/board"))
        func follow(answer: String?) async {
            rig.reset()
            rig.answers["orchard POST /links/resolve"] = answer.map { #"{"link":"\#($0)"}"# }
            rig.opener.follow(.webLink(address))
            await rig.settle()
        }
        await follow(answer: "oppi://thing/board?server=\(ThingRig.orchard)")
        #expect(rig.opened == PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board")))
        #expect(rig.pages.isEmpty)
        #expect(rig.opener.outsideQuestion.asked == nil)

        // Refused, another server's, no server, or more than a thing, a chat or a project.
        for answer in [
            nil, "oppi://thing/board?server=\(ThingRig.greenhouse)", "oppi://thing/board", "oppi://file?host=1&path=/etc/hosts&server=\(ThingRig.orchard)",
            "oppi://sessions?server=\(ThingRig.orchard)", "https://orchard.test:7749/settings",
        ] {
            await follow(answer: answer)
            #expect(rig.pages == [address] && rig.opened == nil, "\(answer ?? "404")")
        }

        rig.reset()
        let other = try #require(URL(string: "https://example.com/at/w/p-1/t/board"))
        rig.opener.follow(.webLink(other, sourceServerID: ThingRig.orchard))
        await rig.settle()
        #expect(rig.asked.isEmpty && rig.pages == [other])
    }

    /// A paired server may be hostile, and what it answers a resolve with is not the only harm: the whole
    /// address goes to it.
    @Test func aServerIsBelievedNoOriginButTheOneItWasPairedAt() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let own = try #require(rig.root.coordinator.connection(for: ThingRig.greenhouse))
        own.serverCapabilities?.things = .init(version: 1, origins: ["https://github.com", "http://greenhouse.test:7749", "https://greenhouse.test"])
        rig.answers["greenhouse POST /links/resolve"] = #"{"link":"oppi://thing/board?server=\#(ThingRig.greenhouse)"}"#
        rig.answers["greenhouse GET /things/board"] = ThingRig.thing("board")
        for foreign in ["https://github.com/orchard/plan?token=secret", "http://greenhouse.test:7749/w", "https://greenhouse.test/w"] {
            for source in [nil, ThingRig.greenhouse] {
                rig.reset()
                let url = try #require(URL(string: foreign))
                rig.opener.follow(.webLink(url, sourceServerID: source))
                await rig.settle()
                #expect(rig.asked.isEmpty && rig.opened == nil && rig.pages == [url], "\(foreign) in \(source ?? "no server's text")")
            }
        }
        // Loopback counts as before: in the server's own text.
        let paired = URL(string: "https://greenhouse.test:7749")
        #expect(WebOrigin.credible(["http://127.0.0.1:8800", "https://GREENHOUSE.test:7749", "https://github.com", "nonsense"], of: paired)
            == ["http://127.0.0.1:8800", "https://GREENHOUSE.test:7749"])
        #expect(WebOrigin.credible(["https://github.com"], of: nil).isEmpty)
    }

    // MARK: - Projects and chats

    @Test func aProjectsLinkOpensThePlacesOwnPageAndAnOppiServersItsList() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let other = try #require(rig.root.coordinator.connection(for: ThingRig.greenhouse))
        let workspace = makeTestWorkspace(id: "w-1", name: "Beds")
        other.workspaceStore.upsert(workspace, serverId: ThingRig.greenhouse)

        try rig.follow("oppi://sessions?workspace=p-1&server=\(ThingRig.orchard)", source: nil)
        await rig.settle()
        let place = ServerPlaceNavTarget(serverId: ThingRig.orchard, placeId: "p-1")
        #expect(rig.root.navigation.currentPlace == .utility(.serverPlace(place)))
        #expect(PaneEntries.entry(for: .utility(.serverPlace(place)))
            == PaneStackEntry(serverId: ThingRig.orchard, route: .sessions(workspace: "p-1")))

        try rig.follow("oppi://sessions?workspace=w-1&server=\(ThingRig.greenhouse)", source: nil)
        await rig.settle()
        #expect(rig.root.navigation.currentPlace == .sessions(WorkspaceNavTarget(serverId: ThingRig.greenhouse, workspace: workspace)))
    }

    @Test func aChatsLinkHandsItsEntryToTheChatAndALinkWithoutOneTakesItBack() async throws {
        let rig = try await ThingRig()
        defer { rig.end() }
        let connection = try #require(rig.root.coordinator.connection(for: ThingRig.orchard))
        connection.sessionStore.upsert(makeTestSession(id: "s-1", workspaceId: "p-1", status: .ready))
        let panes = rig.root.navigation.panes
        try rig.followFromOutside("oppi://session/s-1?at=12&server=\(ThingRig.orchard)")
        #expect(await eventually { panes.pendingEntry(for: "s-1") == 12 })
        try rig.followFromOutside("oppi://session/s-1?server=\(ThingRig.orchard)")
        #expect(await eventually { panes.pendingEntry(for: "s-1") == nil })
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }
}

// MARK: - Fixture

/// Two paired servers, Orchard (one with places) and Greenhouse, answering from `answers`; everything
/// else they are asked is a 404.
@MainActor
final class ThingRig {
    nonisolated static let orchard = "sha256:orchard"
    nonisolated static let greenhouse = "sha256:greenhouse"

    let root: AppRootEnvironment
    let opener: AppOpener
    let places: ScriptedPlaces
    private(set) var pages: [URL] = []
    private let scope: TestURLProtocol.RouteScope
    private let state = OSAllocatedUnfairLock(initialState: (answers: [String: String](), asked: [String](), refusals: [String: String](), statuses: [String: Int]()))

    /// JSON by "<host> <method> <path>".
    var answers: [String: String] {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }
    /// The words a request is refused with, by "<host> <method> <path>?<query>".
    var refusals: [String: String] {
        get { state.withLock { $0.refusals } }
        set { state.withLock { $0.refusals = newValue } }
    }
    /// The status a request is answered with in place of its answer, by "<host> <method> <path>".
    var statuses: [String: Int] {
        get { state.withLock { $0.statuses } }
        set { state.withLock { $0.statuses = newValue } }
    }
    /// What was asked about things and links.
    var asked: [String] { state.withLock { $0.asked } }
    /// The last screen on the main pane's stack, as an entry.
    var opened: PaneStackEntry? {
        if case .entry(let entry)? = root.navigation.workspaceStackRouteElements.last { entry } else { nil }
    }
    var toast: String? { root.coordinator.connections.values.compactMap(\.extensionToast).first }

    init() async throws {
        scope = TestURLProtocol.routeScope { [state] request in
            let host = request.url?.host()?.split(separator: ".").first.map(String.init) ?? ""
            let path = request.url?.path ?? ""
            let key = "\(host) \(request.httpMethod ?? "GET") \(path)"
            let whole = [key, request.url?.query()].compactMap(\.self).joined(separator: "?")
            let (answer, refusal, status) = state.withLock { state in
                if path.hasPrefix("/things/") || path.hasPrefix("/links/") { state.asked.append(whole) }
                return (state.answers[key], state.refusals[whole], state.statuses[key])
            }
            if let status { return try mockJSONResponse(status: status, json: "{}", for: request) }
            if let refusal { return try mockJSONResponse(status: 400, json: #"{"error":"\#(refusal)"}"#, for: request) }
            let missing = #"{"error":"This isn't there, or you can't see it."}"#
            return try mockJSONResponse(status: answer == nil ? 404 : 200, json: answer ?? missing, for: request)
        }
        let made = try await makeTestAppRoot(readyServers: [
            TestReadyServer(id: Self.orchard, name: "Orchard", host: "orchard.test", client: makeTestURLProtocolClient(host: "orchard.test")),
            TestReadyServer(id: Self.greenhouse, name: "Greenhouse", host: "greenhouse.test", client: makeTestURLProtocolClient(host: "greenhouse.test")),
        ])
        let orchard = try #require(made.coordinator.connection(for: Self.orchard))
        let greenhouse = try #require(made.coordinator.connection(for: Self.greenhouse))
        for connection in [orchard, greenhouse] {
            connection.setSplitStreamCapabilitiesForTesting()
            connection.serverCapabilities?.things = .init(version: 1, origins: [])
        }
        orchard.serverCapabilities?.things = .init(version: 1, origins: ["https://orchard.test:7749"])
        places = ScriptedPlaces(on: orchard)
        let defaults = testDefaults(suite: "ThingLinkTests-\(UUID().uuidString)")
        final class Pages { var add: (URL) -> Void = { _ in } }
        let opened = Pages()
        opener = AppOpener(
            coordinator: made.coordinator, navigation: made.navigation, composerDraftStore: made.composerDraftStore,
            intentSessionOpenTrigger: IntentSessionOpenTrigger(
                defaults: defaults, promptFileURL: FileManager.default.temporaryDirectory.appending(path: "thing-links-\(UUID().uuidString).json")
            ),
            browserPresent: { url, _, _ in opened.add(url) }, systemOpen: { _ in }
        )
        root = AppRootEnvironment(
            coordinator: made.coordinator, navigation: made.navigation, themeStore: made.themeStore,
            quickCommentTemplateStore: made.quickCommentTemplateStore, composerDraftStore: made.composerDraftStore,
            chatReaderPayloadStore: made.chatReaderPayloadStore, sessionRows: made.sessionRows, opener: opener
        )
        opened.add = { [weak self] in self?.pages.append($0) }
        opener._browserLinkPreferenceForTesting = .inApp
        opener.sceneDidBecomeActive()
        opener.launchDidFinish()
    }

    static func thing(_ id: String, type: String = "Board", home: String = #"{"session":null,"workspace":"p-1"}"#) -> String {
        #"{"id":"\#(id)","type":"\#(type)","home":\#(home)}"#
    }

    func follow(_ link: String, source: String?) throws {
        opener.follow(AppOpenRequest(url: try #require(URL(string: link)), origin: .link, sourceServerID: source))
    }

    /// As the scene does with a URL another app opened.
    func followFromOutside(_ link: String) throws {
        opener.follow(AppOpenRequest(url: try #require(URL(string: link)), origin: .external), from: .external)
    }

    func settle() async { await opener._waitForOpenToSettleForTesting() }

    /// The next open starts from All Sessions, with nothing asked or said.
    func reset() {
        root.navigation.mainPaneRoute = PaneStack(place: .allSessions)
        state.withLock { $0.asked = [] }
        pages = []
        for connection in root.coordinator.connections.values { connection.extensionToast = nil }
    }

    /// `entry`'s screen in a side pane a relaunch brought back.
    func restored(_ entry: PaneStackEntry) -> UIViewController {
        PaneSplitScreens.make(entry, root: root, actions: .init(
            show: { _ in }, replaceRoot: { _, _ in }, close: { _ in }, follow: { _ in }, restored: { true }
        ))
    }

    func show(_ screen: UIViewController) -> UIWindow {
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    func end() {
        for id in [Self.orchard, Self.greenhouse] { ScopedLockService.shared.forgetServer(id) }
        scope.end()
    }
}
