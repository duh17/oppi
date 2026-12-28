import Foundation
import Testing
import UIKit
@testable import Oppi

/// What a plugin's page shows of a chat or a project locked on this device: its name and Unlock, whatever the row's
/// kind and wherever its lock comes from, until the unlock and again from the next lock on.
@MainActor
@Suite("Plugin screen locks", .serialized)
struct PluginScreenLocksTests {
    private typealias Screen = PluginScreenCardsTests.Screen
    private static let secrets = ["Paint the shed?", "It is grey.", "Yes, green", "Shed › Tools", "Waiting"]

    /// A screen on a server with two listed chats, `s1` in `w1` and `s2` in `w2`, whose locks answer with `answers`.
    @MainActor
    private final class Fixture {
        let serverId = "sha256:page-locks-\(UUID().uuidString)"
        let root: AppRootEnvironment
        let screen: Screen
        let locks: ScopedLockService
        let appLock: AppLockService
        private(set) var opened: [AppOpenRequest] = []
        private(set) var prompts = 0

        init(_ answers: [DeviceOwnerAuthentication.Outcome] = [], scope: String = "server") async throws {
            root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "page-locks.test"))
            let connection = try #require(root.coordinator.connection(for: serverId))
            connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1", name: "Garden"))
            connection.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w2", name: "Kitchen"))
            connection.workspaceStore.workspacesByServer[serverId] = [makeTestWorkspace(id: "w1", name: "Orchard"), makeTestWorkspace(id: "w2", name: "Harbour")]
            let defaults = try #require(UserDefaults(suiteName: "PageLocks.\(UUID().uuidString)"))
            var left = answers[...]
            var asked: () -> Void = {}
            appLock = AppLockService(
                defaults: defaults, availability: { .available }, method: { .faceID },
                authenticator: { _, _ in
                    asked()
                    return left.popFirst() ?? .cancelled
                },
                didTurnOn: {}, isProtectedDataAvailable: { true }
            )
            locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in }, isProtectedDataAvailable: { true })
            locks.sessionLookup = { [root] server, id in root.coordinator.connection(for: server)?.sessionStore.session(id: id) }
            screen = try Screen(undoTime: .seconds(60), scope: scope, root: root)
            screen.page.scopedLocks = locks
            asked = { [weak self] in self?.prompts += 1 }
            root.opener._openRequestObserverForTesting = { [weak self] in
                self?.opened.append($0)
                return true
            }
        }

        /// Everything on the page a person sees or VoiceOver reads.
        var words: String {
            let views = [screen.page.view, screen.window.rootViewController?.presentedViewController?.view].compactMap(\.self)
                .flatMap { $0.descendants(of: UIView.self) }.filter { !$0.isHiddenInTree }
            let elements = screen.page.collectionView.visibleCells.compactMap { ($0 as? SidebarListCell)?.element }
            let actions = elements.flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
            let bar = [screen.page.navigationItem.title, screen.page.title]
                + (screen.page.navigationItem.rightBarButtonItems ?? []).map(\.title)
            return (views.flatMap { [($0 as? UILabel)?.text, ($0 as? UITextView)?.text, ($0 as? UITextField)?.text, $0.accessibilityLabel, $0.accessibilityValue] }
                + bar + actions).compactMap(\.self).joined(separator: "\n")
        }

        /// What stands on the page and behind it, for a failure to say.
        var state: String {
            """
            rows \(screen.page.shownItems), covers \(screen.page.locks.covers.keys.sorted()), prompts \(prompts), asks \(locks.isAuthenticating)
            draft \(screen.page.draft), form \(screen.page.isForm), own \(screen.page.own?.sections.map(\.id) ?? [])
            fields \(screen.page.view.descendants(of: UITextField.self).map { "\($0.accessibilityIdentifier ?? "-")=\($0.text ?? "nil") hidden \($0.isHiddenInTree) focus \($0.isFirstResponder)" })
            editors \(screen.page.view.descendants(of: UITextView.self).map { "\($0.accessibilityIdentifier ?? "-")=\($0.text ?? "nil") hidden \($0.isHiddenInTree)" })
            words \(words)
            """
        }

        func hides(_ secrets: [String] = PluginScreenLocksTests.secrets) -> Bool { !secrets.contains { words.contains($0) } }

        func element(_ section: String, _ row: String) -> UIControl? {
            let id = "screen.test.entry.list.\(section).\(row)"
            return screen.page.collectionView.descendants(of: UIControl.self).first { $0.accessibilityIdentifier == id && !$0.isHiddenInTree }
        }
    }

    /// A question about painting on a card, or in rows as before cards.
    private static func question(_ id: String, _ about: [String: JSONValue], card: Bool = true) -> JSONValue {
        var head: [String: JSONValue] = [
            "kind": .string("item"), "id": .string("\(id).words"), "title": .string("Paint the shed?"), "subtitle": .string("It is grey."),
            "actions": .array([.object(["id": .string("decline"), "title": .string("Decline"), "undo": .bool(true)])]),
        ]
        if card { head["state"] = .string("waiting") }
        head.merge(about) { _, new in new }
        return .object([
            "id": .string(id), "header": .string("Shed › Tools"), "card": .bool(card),
            "rows": .array([
                .object(head),
                .object(["kind": .string("button"), "id": .string("\(id).yes"), "title": .string("Yes, green"), "undo": .bool(true), "action": .string("answer")]),
                .object(["kind": .string("button"), "id": .string("\(id).seen"), "title": .string("Seen"), "action": .string("seen")]),
            ]),
        ])
    }

    private static func page(_ sections: [JSONValue], _ more: [String: JSONValue] = [:]) -> JSONValue {
        .object(["title": .string("Inbox"), "sections": .array(sections)].merging(more) { _, new in new })
    }

    private nonisolated static func link(_ session: String) -> JSONValue { .string("oppi://session/\(session)") }
    private nonisolated static func home(_ session: String?, _ workspace: String?) -> JSONValue {
        .object([("session", session), ("workspace", workspace)].reduce(into: [:]) { $0[$1.0] = $1.1.map(JSONValue.string) })
    }

    enum About: String, CaseIterable {
        case chat, chatOfAProject, unlistedChat, unlistedChatOfAKnownProject, subagent, project, unknownProject, olderRows

        var row: [String: JSONValue] {
            switch self {
            case .chat, .chatOfAProject, .olderRows: ["link": link("s1")]
            case .unlistedChat: ["link": link("s9")]
            case .unlistedChatOfAKnownProject: ["link": link("s9"), "home": home("s9", "w1")]
            case .subagent: ["link": link("s9.scout"), "home": home("s9", "w2")]
            case .project: ["home": home(nil, "w1")]
            case .unknownProject: ["from": .object(["title": .string("Schedules"), "place": .string("Shed › Tools")])]
            }
        }

        func scope(_ server: String) -> ScopedLockScope {
            switch self {
            case .chat, .olderRows: .session(serverId: server, sessionId: "s1")
            case .subagent: .session(serverId: server, sessionId: "s9")
            default: .workspace(serverId: server, workspaceId: "w1")
            }
        }

        var name: String {
            switch self {
            case .chat, .chatOfAProject, .olderRows: "Garden"
            case .unlistedChatOfAKnownProject, .project: "Orchard"
            case .subagent: "Harbour"
            case .unlistedChat, .unknownProject: "Session"
            }
        }

        /// Nobody can say whose it is, and the row says so.
        var isUnplaced: Bool { self == .unlistedChat || self == .unknownProject }
    }

    private static let cannotTell = "Oppi can\u{2019}t tell which project this is from"

    private nonisolated static func item(_ id: String, _ title: String, _ about: [String: JSONValue]) -> JSONValue {
        .object(["kind": .string("item"), "id": .string(id), "title": .string(title), "subtitle": .string("It is grey.")].merging(about) { _, new in new })
    }
    private static func rows(_ rows: [JSONValue]) -> JSONValue { page([.object(["id": .string("a"), "rows": .array(rows)])]) }

    @Test("a locked question is its name and Unlock; unlocked it is as before, and locked again it is covered", arguments: About.allCases)
    func aLockedQuestion(about: About) async throws {
        let fixture = try await Fixture([.cancelled, .success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        fixture.locks.lock(about.scope(fixture.serverId))
        try await screen.draw(Self.page([
            Self.question("shed", about.row, card: about != .olderRows),
            .object(["id": .string("open"), "rows": .array([.object(["kind": .string("text"), "id": .string("open"), "text": .string("Nothing else")])])]),
        ]))
        #expect(await screen.shows { fixture.element("shed", "shed.words") != nil })
        #expect(fixture.hides(), "\(fixture.words)")
        #expect(screen.page.shownItems == ["shed.words", "open"], "One row stands for all of it, and the rest of the page stays")
        let row = try #require(fixture.element("shed", "shed.words"))
        #expect(row.accessibilityLabel == about.name)
        #expect(row.accessibilityValue == (about.isUnplaced ? "Locked, \(Self.cannotTell)" : "Locked"))
        #expect(row.accessibilityHint == (about.isUnplaced ? "Unlock These" : "Unlock"))
        #expect(fixture.words.contains(Self.cannotTell) == about.isUnplaced)
        #expect(screen.page.rowActions(for: "shed.words").isEmpty && screen.page.rowMenu(for: "shed.words") == nil)

        row.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { fixture.prompts == 1 && !fixture.locks.isAuthenticating })
        #expect(await screen.shows { fixture.hides() }, "He cancelled")
        try #require(fixture.element("shed", "shed.words")).sendActions(for: .touchUpInside)
        #expect(await screen.shows { fixture.words.contains("Paint the shed?") && screen.page.shownItems.count >= 2 })
        #expect(screen.acts.isEmpty && fixture.opened.isEmpty, "The question shows; nothing was answered or opened")
        screen.page.act("seen", row: "shed.seen", section: "shed")
        #expect(await screen.shows { screen.actedRows == ["shed.seen"] }, "Open now, it asks no more")
        #expect(fixture.prompts == 2)

        fixture.appLock.appDidEnterBackground()
        #expect(await screen.shows { fixture.hides() }, "\(fixture.words)")
    }

    /// Where a plugin's view is opened: on a project's page, and in a chat whose server says that it goes whole.
    enum ViewOf: String, CaseIterable { case project, chat }

    @Test("a plugin's view goes behind the lock of its project or chat whole, titles too, each time the lock falls", arguments: ViewOf.allCases)
    func aPluginsView(of place: ViewOf) async throws {
        let fixture = try await Fixture([.success], scope: place == .project ? "workspace:w1" : "session:s1")
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        if place == .project {
            let entry = PaneStackEntry(serverId: fixture.serverId, route: .panel(session: nil, id: "acme.harvest", workspace: "w1", page: nil))
            let opened = try #require(PluginViewScreens.screen(for: entry, root: fixture.root, close: nil) as? PluginScreenViewController)
            #expect(opened.scope == screen.page.scope)
            screen.page.locks.about = opened.locks.about
        } else {
            screen.page.locks.about = screen.page.scopedChatLockTarget
        }
        try await screen.draw(Self.page([.object(["id": .string("a"), "header": .string("Shed › Tools"), "rows": .array([
            .object(["kind": .string("text"), "id": .string("words"), "text": .string("It is grey.")]),
            Self.item("one", "Paint the shed?", ["push": .string("month")]),
        ])])], ["note": .string("Waiting")]))
        #expect(fixture.words.contains("Paint the shed?"))
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await screen.shows { fixture.hides() }, "\(fixture.words)")
        #expect(screen.page.shownItems == [PluginScreenViewController.lockedRow])
        screen.page.uncover(PluginScreenViewController.lockedRow)
        #expect(await screen.shows { fixture.words.contains("Paint the shed?") && fixture.words.contains("It is grey.") })
        fixture.appLock.appDidEnterBackground()
        #expect(await screen.shows { fixture.hides() }, "\(fixture.words)")
        #expect(screen.page.title != "Inbox")
    }

    /// A page about what is open, while one project is locked elsewhere.
    enum Open: CaseIterable {
        case subagents, subagentsOfAnUnlistedChat, archive, inbox

        var scope: String {
            switch self {
            case .subagents: "session:s2"
            case .subagentsOfAnUnlistedChat: "session:s8"
            case .archive, .inbox: "server"
            }
        }

        /// `home`: as the present plugin sends it.
        func rows(home sends: Bool) -> [JSONValue] {
            func row(_ id: String, _ link: String?, _ session: String?, _ workspace: String?) -> JSONValue {
                PluginScreenLocksTests.item(id, "Open \(id)", (link.map { ["link": PluginScreenLocksTests.link($0)] } ?? [:])
                    .merging(sends ? ["home": PluginScreenLocksTests.home(session, workspace)] : [:]) { _, new in new })
            }
            return switch self {
            case .subagents: [row("one", "s2.1", "s2", nil), row("two", "s2.2", "s2", nil)]
            case .subagentsOfAnUnlistedChat: [row("one", "s8.1", "s8", nil)]
            case .archive: [row("one", "old", "old", "w2"), row("two", nil, nil, "w3")]
            case .inbox: [row("one", "s2", "s2", "w2")]
            }
        }
    }

    @Test("with one project locked everything of the open ones shows, also from a plugin that sends no home", arguments: Open.allCases, [true, false])
    func whatIsOpenStaysOpen(open: Open, sendsHome: Bool) async throws {
        let fixture = try await Fixture(scope: open.scope)
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        if open == .archive { screen.page.locks.place = "w2" }
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        let rows = open.rows(home: sendsHome)
        try await screen.draw(Self.rows(rows))
        #expect(await screen.shows { screen.page.shownItems.count == rows.count })
        #expect(screen.page.locks.covers.isEmpty && fixture.words.contains("Open one") && fixture.words.contains("It is grey."), "\(fixture.words)")
    }

    @Test("one unlock opens what nobody can place on that page, and no project, chat, server or other page")
    func whatNobodyCanPlace() async throws {
        let fixture = try await Fixture([.success, .success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        let from: JSONValue = .object(["title": .string("Schedules"), "place": .string("Shed › Tools")])
        try await screen.draw(Self.rows([
            Self.item("far", "Paint the shed?", ["link": Self.link("far")]),
            Self.item("other", "Yes, green", ["from": from]),
            Self.item("known", "Waiting", ["link": Self.link("s1")]),
        ]))
        #expect(await screen.shows { fixture.hides() && screen.page.locks.covers.count == 3 }, "\(fixture.words)")
        #expect(["far", "other", "known"].map { fixture.element("a", $0)?.accessibilityLabel } == ["Session", "Session", "Garden"])
        try #require(fixture.element("a", "other")).sendActions(for: .touchUpInside)
        #expect(await screen.shows { fixture.words.contains("Paint the shed?") && fixture.words.contains("Yes, green") })
        #expect(fixture.prompts == 1 && Array(screen.page.locks.covers.keys) == ["known"] && fixture.hides(["Waiting"]))
        let locks = fixture.locks
        for target: ScopedLockTarget in [
            .workspace(serverId: fixture.serverId, workspaceId: "w1"), locks.sessionTarget(serverId: fixture.serverId, sessionId: "s1"),
            locks.contentTarget(serverId: fixture.serverId, sessionId: "far", unplacedIn: "another page"),
        ] {
            #expect(locks.isLocked(target), "\(target)")
        }
        // Once its server says it is in the locked project, it is.
        try #require(fixture.root.coordinator.connection(for: fixture.serverId)).sessionStore.upsert(makeTestSession(id: "far", workspaceId: "w1", name: "Far"))
        #expect(await screen.shows { fixture.element("a", "far")?.accessibilityLabel == "Far" })
        fixture.appLock.appDidEnterBackground()
        #expect(await screen.shows { fixture.hides() })
    }

    @Test("a lock on any of what a row names holds it, whichever of them the page would rather have")
    func homeAgainstLink() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        let bare = String(fixture.serverId.dropFirst("sha256:".count))
        try await screen.draw(Self.rows([
            Self.item("live", "Paint the shed?", ["link": Self.link("s1"), "home": Self.home(nil, "w2")]),
            Self.item("session", "Paint the shed?", ["link": Self.link("s2"), "home": Self.home("s1", nil)]),
            Self.item("workspace", "Paint the shed?", ["link": Self.link("s2"), "home": Self.home("s2", "w1")]),
            Self.item("spelled", "Paint the shed?", ["link": .string("oppi://session/s1?server=\(bare)")]),
            Self.item("web", "Paint the shed?", ["url": .string("https://example.com"), "home": Self.home(nil, "w1")]),
            Self.item("open", "Water it?", ["link": Self.link("s2"), "home": Self.home("s2", "w2")]),
        ]))
        #expect(await screen.shows { Set(screen.page.locks.covers.keys) == ["live", "session", "workspace", "spelled", "web"] }, "\(screen.page.locks.covers.keys)")
        #expect(!fixture.words.contains("Paint the shed?") && fixture.words.contains("Water it?"))
    }

    @Test("a web page dragged out of a project's page goes under its lock; of its web links only a button's is a sign-in")
    func webPagesOfAPage() async throws {
        let fixture = try await Fixture(scope: "workspace:w1")
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        let button: JSONValue = .object(["kind": .string("button"), "id": .string("open"), "title": .string("Open Sign-In Page"), "url": .string("https://example.com/in")])
        try await screen.draw(Self.rows([
            Self.item("site", "Ferns", ["link": .string("oppi://browser?url=https://example.com/ferns")]),
            Self.item("web", "Moss", ["url": .string("https://example.com/moss")]),
            button,
        ]))
        let drag = try #require(screen.page.indexPath(for: "site").flatMap { screen.page.dragItems(at: $0).first })
        guard case .entry(let entry)? = (drag.localObject as? PaneDragPayload)?.content else {
            Issue.record("the row drags no page")
            return
        }
        #expect(entry.openedIn == [PaneLinkSource(serverId: fixture.serverId, workspaceId: "w1")])

        screen.page.openItem(try #require(screen.page.locate("web")?.row))
        screen.page.tapButton(try #require(screen.page.locate("open")?.row), section: "a")
        #expect(fixture.opened == [
            .webLink(try #require(URL(string: "https://example.com/moss")), sourceServerID: fixture.serverId),
            .webLink(try #require(URL(string: "https://example.com/in")), sourceServerID: fixture.serverId, isSignIn: true),
        ])
    }

    @Test("the lock of a project above holds a question however it names its place, on the page and in an alert")
    func aLockAboveTheProject() async throws {
        let fixture = try await Fixture([.cancelled, .success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        let locks = fixture.locks
        locks.rememberProjects(serverId: fixture.serverId, parents: ["farm": "", "w1": "farm", "w2": ""])
        let farm = ScopedLockScope.workspace(serverId: fixture.serverId, workspaceId: "farm")
        locks.lock(farm)
        try await screen.draw(Self.rows([
            Self.item("live", "Paint the shed?", ["link": Self.link("s1"), "home": Self.home(nil, "w2")]),
            Self.item("session", "Paint the shed?", ["link": Self.link("s2"), "home": Self.home("s1", nil)]),
            Self.item("workspace", "Paint the shed?", ["link": Self.link("s2"), "home": Self.home("s2", "w1")]),
            Self.item("project", "Paint the shed?", ["home": Self.home(nil, "w1")]),
            // The phone has not heard yet where this project is.
            Self.item("new", "Paint the shed?", ["home": Self.home(nil, "w9")]),
            Self.item("open", "Water it?", ["link": Self.link("s2"), "home": Self.home("s2", "w2")]),
        ]))
        let all: Set = ["live", "session", "workspace", "project", "new"]
        #expect(await screen.shows { Set(screen.page.locks.covers.keys) == all }, "\(screen.page.locks.covers.keys)")
        #expect(!fixture.words.contains("Paint the shed?") && fixture.words.contains("Water it?"))

        let alerts = PushRedactionSnapshot(
            appLockEnabled: false, lockedScopes: [.init(serverId: fixture.serverId, workspaceId: "farm", sessionId: nil)],
            openProjects: locks.openProjects
        )
        for (project, hides) in [("w1", true), ("w9", true), ("w2", false)] {
            #expect(alerts.redacts(serverId: fixture.serverId, workspaceId: project, sessionId: "s", parentSessionIds: []) == hides, "\(project)")
        }

        let target = try #require(screen.page.locks.covers["session"]?.target)
        #expect(await !locks.authorize(target))
        #expect(Set(screen.page.locks.covers.keys) == all)
        #expect(await locks.authorize(target))
        #expect(await screen.shows { screen.page.locks.covers.isEmpty && fixture.words.contains("Paint the shed?") })
        #expect(fixture.prompts == 2 && locks.flags == [farm])
        fixture.appLock.appDidEnterBackground()
        #expect(await screen.shows { Set(screen.page.locks.covers.keys) == all })
    }

    @Test("a row that links a locked chat's or project's file, Git, panel or list is its name", arguments: [
        "file?session=s1&path=a.md", "file?workspace=w1&path=a.md", "files?workspace=w1", "git?workspace=w1", "git/commit/abc123?workspace=w1",
        "panel?session=s1&id=jobs", "sessions?workspace=w1", "thread/s1",
    ])
    func otherLinks(link: String) async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        try await screen.draw(Self.rows([Self.item("one", "Paint the shed?", ["link": .string("oppi://\(link)")])]))
        #expect(await screen.shows { fixture.element("a", "one")?.accessibilityLabel.map { ["Garden", "Orchard"].contains($0) } == true })
        #expect(fixture.hides(), "\(fixture.words)")
    }

    @Test("a page changes nothing the lock service keeps: no parent, and no project of a chat")
    func aPageTeachesNothing() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        let (locks, server) = (fixture.locks, fixture.serverId)
        locks.rememberParent(serverId: server, childSessionId: "far", parentSessionId: "s1")
        locks.lock(.session(serverId: server, sessionId: "s1"))
        try await screen.draw(Self.rows([
            Self.item("one", "Paint the shed?", ["link": Self.link("far"), "home": Self.home("s2", "w2")]),
            Self.item("two", "Water it?", ["link": Self.link("new"), "home": Self.home("s2", "w2")]),
        ]))
        #expect(await screen.shows { fixture.element("a", "one") != nil && fixture.words.contains("Water it?") })
        #expect(locks.knownParent(serverId: server, childSessionId: "far") == "s1" && locks.knownParent(serverId: server, childSessionId: "new") == nil)
        #expect(locks.isLocked(locks.sessionTarget(serverId: server, sessionId: "far")) && fixture.hides(["Paint the shed?"]))
    }

    @Test("the falling lock closes what the page asked, and leaves the question about a provider to be answered")
    func whatStandsOverThePage() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        try await screen.draw(Self.page([Self.question("shed", ["link": Self.link("s1")])]))
        screen.page.ask(.init(title: "Paint the shed?", message: nil, button: "Yes, green"), destructive: false, identifier: "ask", anchor: nil) {}
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert.map { !$0.isBeingPresented } == true })
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.layout()
            return screen.window.rootViewController?.presentedViewController == nil
        })

        fixture.locks.forgetServer(fixture.serverId)
        #expect(await screen.shows { fixture.words.contains("Paint the shed?") })
        let recipient = try #require(AISharingConsent.Recipient.modelProvider("anthropic"))
        let page = screen.page
        let asked = Task { await AISharingConsentSheetViewController.ask(about: recipient, from: page) }
        let sheet = try #require(await ConsentSheet.find(in: screen.window)).controller
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        #expect(await screen.shows { page.locks.covers.count == 1 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { sheet.presentingViewController != nil && !sheet.isBeingDismissed })
        try #require(sheet.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "aiConsent.allow" }).sendActions(for: .primaryActionTriggered)
        #expect(await asked.value)
    }

    @Test("an answer, a decline and Seen given to what is locked meanwhile ask first, and go only then")
    func anActAsksFirst() async throws {
        let fixture = try await Fixture([.cancelled, .cancelled, .success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        try await screen.draw(Self.page([Self.question("shed", ["link": Self.link("s1")])]))
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        // As a confirmation that stood open when the lock fell answers.
        screen.page.answer("decline", title: "Decline", undo: true, row: "shed.words", section: "shed")
        #expect(await waitForMainActorCondition { fixture.prompts == 1 && !fixture.locks.isAuthenticating })
        screen.page.act("seen", row: "shed.seen", section: "shed")
        #expect(await waitForMainActorCondition { fixture.prompts == 2 && !fixture.locks.isAuthenticating })
        #expect(screen.page.held.isEmpty && screen.acts.isEmpty)
        screen.page.act("seen", row: "shed.seen", section: "shed")
        #expect(await screen.shows { screen.actedRows == ["shed.seen"] })
    }

    @Test("History and any list that names a locked chat show each by its name, and a tap unlocks and opens it")
    func oneRowOfAList() async throws {
        let fixture = try await Fixture([.success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        func past(_ id: String, _ title: String, _ about: [String: JSONValue]) -> JSONValue {
            .object(["kind": .string("item"), "id": .string(id), "title": .string(title), "subtitle": .string("Your answer: \(title)")]
                .merging(about) { _, new in new })
        }
        try await screen.draw(Self.page([.object(["id": .string("history"), "header": .string("History"), "rows": .array([
            past("a", "Paint the shed?", ["link": Self.link("s1")]), past("b", "Water it?", ["home": Self.home(nil, "w1")]),
        ])])], ["search": .object(["prompt": .string("Search")])]))
        #expect(await screen.shows { fixture.element("history", "a")?.accessibilityLabel == "Garden" })
        #expect(fixture.hides() && fixture.words.contains("Water it?") && fixture.words.localizedCaseInsensitiveContains("History"))
        // A search finds it by its name alone.
        screen.page.query = "Paint"
        #expect(await screen.shows { !screen.page.shownItems.contains("a") })
        screen.page.query = "Garden"
        #expect(await screen.shows { screen.page.shownItems == ["a"] })
        screen.page.query = ""
        #expect(await screen.shows { fixture.element("history", "a") != nil })
        try #require(fixture.element("history", "a")).sendActions(for: .touchUpInside)
        #expect(await screen.shows { fixture.opened.count == 1 && fixture.words.contains("Paint the shed?") })
        #expect(fixture.prompts == 1)
    }

    @Test("a question's own page is covered whole when the lock falls, and has what was typed and picked after each unlock")
    func theOpenPage() async throws {
        let fixture = try await Fixture([.success, .success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        func form(_ headline: String) -> JSONValue {
            Self.page([
                Self.question("shed", ["link": Self.link("s1"), "title": .string(headline)]),
                .object(["id": .string("own"), "header": .string("Waiting"), "rows": .array([
                    .object(["kind": .string("choice"), "id": .string("pick"), "label": .string("Your pick"), "value": .string(""), "open": .bool(true), "options": .array([
                        .object(["value": .string(""), "title": .string("None")]), .object(["value": .string("0"), "title": .string("Leaf")]),
                        .object(["value": .string("1"), "title": .string("Moss")]),
                    ])]),
                    .object(["kind": .string("field"), "id": .string("remark"), "placeholder": .string("A remark")]),
                    .object(["kind": .string("field"), "id": .string("other"), "placeholder": .string("Another")]),
                    .object(["kind": .string("field"), "id": .string("long"), "placeholder": .string("More"), "input": .string("multiline")]),
                ])]),
            ], [
                "submit": .object(["title": .string("Send green"), "action": .string("submit")]), "foot": .array([.string("shed.seen")]),
                "bar": .array([.object(["id": .string("more"), "title": .string("More green"), "action": .string("more")])]),
            ])
        }
        func field(_ id: String) -> UITextField? {
            screen.page.view.descendants(of: UITextField.self).first { $0.accessibilityIdentifier == "screen.test.entry.list.own.\(id)" && !$0.isHiddenInTree }
        }
        func editor() -> UITextView? {
            screen.page.view.descendants(of: UITextView.self).first { $0.accessibilityIdentifier == "screen.test.entry.list.own.long" && !$0.isHiddenInTree }
        }
        func picked() -> [String] {
            screen.page.view.descendants(of: AskOptionControl.self).filter { !$0.isHiddenInTree && $0.accessibilityTraits.contains(.selected) }
                .compactMap(\.accessibilityIdentifier)
        }
        try await screen.draw(form("Paint the shed?"))
        // He types and picks in what stands on the page, and the keyboard is still up as the lock falls.
        let remark = try #require(field("remark"), "\(fixture.state)")
        _ = remark.becomeFirstResponder()
        remark.text = "Darker"
        remark.sendActions(for: .editingChanged)
        let long = try #require(editor(), "\(fixture.state)")
        long.text = "Two coats"
        long.delegate?.textViewDidChange?(long)
        try #require(screen.page.view.descendants(of: AskOptionControl.self).first { $0.accessibilityIdentifier == "ask.option.1" }).sendActions(for: .touchUpInside)
        func hasAllOfIt() -> Bool {
            fixture.words.contains("Send green") && field("remark")?.text == "Darker" && field("other")?.text == "" && editor()?.text == "Two coats"
                && picked() == ["ask.option.1"]
        }
        #expect(await screen.shows(hasAllOfIt), "Before the lock: \(fixture.state)")

        let secrets = Self.secrets + ["Send green", "More green", "Darker", "Two coats", "Moss", "Inbox", "Paint it now?"]
        func isCovered() async -> Bool {
            await screen.shows { fixture.hides(secrets) && field("remark") == nil && screen.page.title == "Garden" }
        }
        func unlock() throws {
            try #require(
                screen.page.collectionView.descendants(of: UIControl.self).first { $0.accessibilityIdentifier == "screen.test.entry.list.locked" },
                "\(fixture.state)"
            ).sendActions(for: .touchUpInside)
        }
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        #expect(await isCovered(), "\(fixture.state)")
        #expect(!remark.isFirstResponder)
        // The server sends the page anew meanwhile.
        try screen.sendValue(form("Paint it now?"))
        #expect(await screen.shows { screen.page.own?.sections.first?.rows.first?.title == "Paint it now?" })
        #expect(await isCovered(), "\(fixture.state)")
        try unlock()
        #expect(await screen.shows { hasAllOfIt() && fixture.words.contains("Paint it now?") }, "After the unlock: \(fixture.state)")

        // The time of the unlock runs out, as Oppi locks or leaves the foreground.
        fixture.appLock.appDidEnterBackground()
        #expect(await isCovered(), "\(fixture.state)")
        try unlock()
        #expect(await screen.shows(hasAllOfIt), "After the second unlock: \(fixture.state)")
        #expect(fixture.prompts == 2 && screen.acts.isEmpty)
    }

    @Test("a page opened from something locked is behind its lock without naming it, and so is a file")
    func whatWasOpenedFromIt() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        try await screen.draw(Self.page([
            Self.question("shed", ["link": Self.link("s9"), "home": Self.home("s9", "w1")]),
        ]))
        let about = try #require(screen.page.lockTarget(ofRow: "shed.yes"))
        screen.page.open(page: "answer", about: about)
        let next = try #require(screen.page.navigationController?.topViewController as? PluginScreenViewController)
        #expect(next !== screen.page)
        next.receive(.value(watch: next.watchId ?? "", value: Self.page([.object(["id": .string("a"), "rows": .array([
            .object(["kind": .string("text"), "id": .string("a"), "text": .string("Paint the shed?")]),
        ])])])))
        #expect(next.content?.sections.first?.rows.first?.text == "Paint the shed?")
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await waitForMainActorCondition {
            next.updatePropertiesIfNeeded()
            return next.content?.sections.flatMap(\.rows).map(\.title) == ["Orchard"]
        })
        // A file of the host's doesn't say what it is shown for.
        var file = WorkspaceLinkedFileNavTarget.hostFile(serverId: fixture.serverId, workspaceId: "", path: "/srv/shed.png")
        file.lock = about
        #expect(fixture.locks.isLocked(WorkspaceLinkedFileViewController.lockTarget(for: file)))
    }

    /// Pages opened from a page that is itself of a project, a chat or a server, none of whose rows names one.
    enum Inside: CaseIterable {
        case project, projectAbove, projectsView, chatsView, server

        var scope: String {
            switch self {
            case .project, .projectAbove, .server: "server"
            case .projectsView: "workspace:w1"
            case .chatsView: "session:s1"
            }
        }

        func locked(_ server: String) -> ScopedLockScope {
            switch self {
            case .project, .projectsView: .workspace(serverId: server, workspaceId: "w1")
            case .projectAbove: .workspace(serverId: server, workspaceId: "farm")
            case .chatsView: .session(serverId: server, sessionId: "s1")
            case .server: .server(serverId: server)
            }
        }
    }

    @Test("a page behind the page of what is locked covers itself as Oppi is left, with its question, and does nothing before the unlock", arguments: Inside.allCases, [false, true])
    func aPageBehindIt(inside: Inside, isSheet: Bool) async throws {
        let fixture = try await Fixture([.success, .cancelled, .success], scope: inside.scope)
        let (screen, locks) = (fixture.screen, fixture.locks)
        defer { hideTestWindow(screen.window) }
        locks.rememberProjects(serverId: fixture.serverId, parents: ["farm": "", "w1": "farm", "w2": ""])
        if [.project, .projectAbove].contains(inside) { screen.page.locks.place = "w1" }
        try await screen.draw(Self.rows([.object(["kind": .string("item"), "id": .string("manage"), "title": .string("Rename or archive"), "push": .string("w1/manage")])]))
        locks.lock(inside.locked(fixture.serverId))
        #expect(await locks.authorize(inside == .chatsView ? locks.sessionTarget(serverId: fixture.serverId, sessionId: "s1") : .workspace(serverId: fixture.serverId, workspaceId: "w1")))

        let about = screen.page.lockTarget(ofRow: "manage")
        if isSheet { screen.page.present(page: "w1/manage", about: about) } else { screen.page.open(page: "w1/manage", about: about) }
        func top() -> PluginScreenViewController? {
            let stack = isSheet ? screen.window.rootViewController?.presentedViewController as? UINavigationController : screen.page.navigationController
            return stack?.topViewController as? PluginScreenViewController
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { top().map { $0 !== screen.page && $0.watchId != nil } == true })
        let next = try #require(top())
        next.receive(.value(watch: next.watchId ?? "", value: Self.page([.object(["id": .string("a"), "rows": .array([
            .object(["kind": .string("text"), "id": .string("a"), "text": .string("Paint the shed?")]),
            .object(["kind": .string("button"), "id": .string("archive"), "title": .string("Yes, green"), "action": .string("archive")]),
        ])])])))
        func shows(_ rows: [String]) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(3)) {
                next.setNeedsUpdateProperties()
                next.updatePropertiesIfNeeded()
                return next.shownItems == rows
            }
        }
        #expect(await shows(["a", "archive"]))
        next.ask(.init(title: "Paint the shed?", message: nil, button: "Yes, green"), destructive: true, identifier: "ask", anchor: nil) {}
        let question = try #require(next.locks.confirmation)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { !question.isBeingPresented })

        fixture.appLock.appDidEnterBackground()
        #expect(await shows([PluginScreenViewController.lockedRow]), "\(next.shownItems)")
        #expect(next.title != "Inbox" && !next.view.descendants(of: UILabel.self).contains { $0.text == "Paint the shed?" && !$0.isHiddenInTree })
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { question.presentingViewController == nil })
        // As a question that was answered while the lock fell.
        next.act("archive", row: "archive", section: "a")
        #expect(await waitForMainActorCondition { fixture.prompts == 2 && !locks.isAuthenticating })
        #expect(next.pending.isEmpty && next.content?.sections.first?.id == PluginScreenViewController.lockedSection, "He cancelled")
        // One more page in is no way around it.
        next.open(page: "w1/more", about: next.lockTarget(ofRow: nil))
        let stack = try #require(next.navigationController)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { stack.topViewController !== next && stack.transitionCoordinator == nil })
        let last = try #require(stack.topViewController as? PluginScreenViewController)
        last.receive(.value(watch: last.watchId ?? "", value: Self.rows([Self.item("one", "Paint the shed?", [:])])))
        last.redraw()
        #expect(last.content?.sections.map(\.id) == [PluginScreenViewController.lockedSection])
        stack.popViewController(animated: false)
        #expect(await waitForMainActorCondition { next.isShowing })
        next.uncover(PluginScreenViewController.lockedRow)
        #expect(await shows(["a", "archive"]))
        #expect(fixture.prompts == 3)
    }

    @Test("a page opened from a row is behind the lock of what the row names and of the page's project")
    func bothLocks() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        screen.page.locks.place = "w1"
        try await screen.draw(Self.rows([Self.item("one", "Water it?", ["home": Self.home("s2", "w2"), "push": .string("w1/one")])]))
        let about = try #require(screen.page.lockTarget(ofRow: "one"))
        for workspace in ["w1", "w2"] {
            let scope = ScopedLockScope.workspace(serverId: fixture.serverId, workspaceId: workspace)
            fixture.locks.lock(scope)
            #expect(fixture.locks.isLocked(about), "\(workspace)")
            fixture.locks.forgetServer(fixture.serverId)
            #expect(!fixture.locks.isLocked(about))
        }
    }

    @Test("an answer held when the lock falls still leaves once, unseen, and its refusal says nothing of it")
    func aHeldAnswer() async throws {
        let fixture = try await Fixture([.success])
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        try await screen.draw(Self.page([Self.question("shed", ["link": Self.link("s1")])]))
        try screen.tap("shed", "shed.yes")
        #expect(await screen.shows { screen.button("shed", "shed.yes", ".undo") != nil })
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await screen.shows { fixture.hides(Self.secrets + ["Sending", "Undo"]) }, "\(fixture.words)")
        #expect(screen.acts.isEmpty && screen.page.held.count == 1)
        screen.page.sendHeldAnswers()
        #expect(await screen.shows { screen.actedRows == ["shed.yes"] })
        try screen.answer(ok: false, message: "The shed is private.")
        #expect(await screen.shows { screen.alert != nil })
        #expect(screen.alert?.title == "Your answer wasn\u{2019}t taken" && screen.alert?.message == "Unlock the chat to see it")
        #expect(fixture.hides(Self.secrets + ["The shed is private."]) && screen.acts.count == 1)
        screen.window.rootViewController?.dismiss(animated: false)
    }

    @Test("a refusal told before the lock falls takes its words back")
    func aRefusalFollowsTheLock() async throws {
        let fixture = try await Fixture()
        let screen = fixture.screen
        defer { hideTestWindow(screen.window) }
        try await screen.draw(Self.page([Self.question("shed", ["link": Self.link("s1")])]))
        try screen.tap("shed", "shed.yes")
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition { screen.acts.count == 1 })
        try screen.answer(ok: false, message: "The shed is private.")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert?.message?.contains("The shed is private.") == true })
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: "s1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert?.message == "Unlock the chat to see it" })
        screen.window.rootViewController?.dismiss(animated: false)
    }
}
