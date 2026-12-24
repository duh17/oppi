import Foundation
import Testing
import UIKit
@testable import Oppi

/// A chat's views, from `protocol/screens.json`: the index page (`pages.chatIndex`) a durable chat
/// watches in `session:<id>`, and `/server/info` `chat`, which says what each view opens in. The
/// pills are the index's items, each opening the view its link names in that chat.
@MainActor
@Suite("Chat views")
struct ChatViewsTests {
    private struct Fixture: Decodable {
        struct Index: Decodable {
            let entry: String
            let scope: String
            let page: String
        }

        let serverInfo: JSONValue
        let chatIndex: Index
        let pages: [String: JSONValue]
    }

    private static func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json"))
    }

    private static func page(_ value: JSONValue) throws -> PluginScreenPage {
        try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(value))
    }

    private static let sessionId = "2f6c1a9e-session"

    @Test func theIndexIsOnePillPerViewFromItsSummary() throws {
        let fixture = try Self.fixture()
        // The app watches the index the server serves, in the chat's own scope.
        #expect(fixture.chatIndex.entry == ChatViews.indexEntry)
        #expect(fixture.chatIndex.page == ChatViews.indexPage)
        #expect(fixture.chatIndex.scope == ChatViews.scope(sessionId: Self.sessionId))

        let index = try Self.page(try #require(fixture.pages["chatIndex"]))
        let pills = ChatViews.pills(in: index, sessionId: Self.sessionId)
        #expect(pills == [
            ChatViewPill(id: "example-board", title: "Board", symbol: "list.bullet", status: .init(text: "1 open", tone: "accent")),
            ChatViewPill(id: "example-shelf", title: "Shelf", symbol: "tray", status: .init(text: "2 places")),
        ])
        #expect(pills.first?.route(sessionId: Self.sessionId) == .panel(session: Self.sessionId, id: "example-board"))
        // Another chat's index lists none of this chat's views.
        #expect(ChatViews.pills(in: index, sessionId: "another-session").isEmpty)
    }

    @Test func aRowThatIsNotAViewOfThisChatHasNoPill() throws {
        func item(_ id: String, link: String?, title: String? = "View") -> JSONValue {
            var row: [String: JSONValue] = ["kind": .string("item"), "id": .string(id)]
            if let title { row["title"] = .string(title) }
            if let link { row["link"] = .string(link) }
            return .object(row)
        }
        let page = try Self.page(.object([
            "title": .string("Chat"),
            "sections": .array([.object([
                "id": .string("views"),
                "rows": .array([
                    item("kept", link: "oppi://panel?session=\(Self.sessionId)&id=kept&page=detail"),
                    item("no-link", link: nil),
                    item("file", link: "oppi://file?session=\(Self.sessionId)&path=a.md"),
                    item("server", link: "oppi://panel?id=oppi.skills"),
                    item("elsewhere", link: "oppi://panel?session=\(Self.sessionId)&id=x&server=sha256:aa"),
                    item("untitled", link: "oppi://panel?session=\(Self.sessionId)&id=untitled", title: nil),
                    .object(["kind": .string("value"), "id": .string("v"), "label": .string("A"), "value": .string("b")]),
                ]),
            ])]),
        ]))
        let pills = ChatViews.pills(in: page, sessionId: Self.sessionId)
        #expect(pills.map(\.id) == ["kept"])
        #expect(pills.first?.page == "detail")
    }

    @Test func aPillSaysItsStatusItsRunningCountAndItsProgressAsText() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pill = ChatViewPill(
            id: "jobs", title: "Jobs", status: .init(text: "2 running", tone: "accent"),
            since: start.timeIntervalSince1970 * 1000, progress: 0.418
        )
        #expect(pill.detail(at: start.addingTimeInterval(83)) == "2 running \u{00B7} 1:23 \u{00B7} 42%")
        #expect(pill.detail(at: start.addingTimeInterval(84)) == "2 running \u{00B7} 1:24 \u{00B7} 42%")
        #expect(ChatViewPill(id: "plain", title: "Plain").detail(at: start) == nil)

        // Tallies omit zero values and carry their tone on the pill above the composer.
        let withTallies = ChatViewPill(
            id: "crew", title: "Crew", symbol: "person.2",
            tallies: [
                PluginScreenTally(title: "Needs you", value: 1, tone: "warning"),
                PluginScreenTally(title: "Working", value: 2, tone: "accent"),
                PluginScreenTally(title: "Failed", value: 0, tone: "danger"),
                PluginScreenTally(title: "Done", value: 14, tone: "secondary"),
            ]
        )
        #expect(withTallies.visibleTallies.map(\.title) == ["Needs you", "Working", "Done"])
        #expect(withTallies.detail(at: start) == "1 Needs you \u{00B7} 2 Working \u{00B7} 14 Done")

        let allZero = ChatViewPill(
            id: "empty-crew", title: "Crew",
            tallies: [PluginScreenTally(title: "Failed", value: 0, tone: "danger")]
        )
        #expect(allZero.visibleTallies.isEmpty)
        #expect(allZero.detail(at: start) == nil)
    }

    @Test func aChatViewPillDrawsNonZeroTalliesInTheirTonesAboveTheComposer() throws {
        let indexPage = try Self.page(.object([
            "title": .string("Chat"),
            "sections": .array([.object([
                "id": .string("views"),
                "rows": .array([.object([
                    "kind": .string("item"),
                    "id": .string("crew"),
                    "title": .string("Crew"),
                    "symbol": .string("person.2"),
                    "link": .string("oppi://panel?session=\(Self.sessionId)&id=crew"),
                    "tallies": .array([
                        .object(["title": .string("Needs you"), "value": .number(1), "tone": .string("warning")]),
                        .object(["title": .string("Working"), "value": .number(2), "tone": .string("accent")]),
                        .object(["title": .string("Failed"), "value": .number(0), "tone": .string("danger")]),
                        .object(["title": .string("Done"), "value": .number(9), "tone": .string("secondary")]),
                    ]),
                ])]),
            ])]),
        ]))
        let pills = ChatViews.pills(in: indexPage, sessionId: Self.sessionId)
        #expect(pills.count == 1)
        #expect(pills[0].visibleTallies.map(\.value) == [1, 2, 9])

        let panel = ExtensionSurfacePanelView(
            placement: .aboveEditor,
            actions: ExtensionSurfaceDrawerActions(openReader: { _ in })
        )
        let themeID: ThemeID = .dark
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: ExtensionSurfaceState(),
            themeID: themeID,
            collapseRequestID: 0,
            chatViews: pills
        ))

        func descendants(of view: UIView) -> [UIView] {
            view.subviews.flatMap { [$0] + descendants(of: $0) }
        }
        let pillControl = try #require(
            descendants(of: panel).first { $0.accessibilityIdentifier == "extension-strip-aboveEditor-pill-view-crew" }
        )
        #expect(pillControl.accessibilityValue == "1 Needs you \u{00B7} 2 Working \u{00B7} 9 Done")
        let tallyLabel = try #require(
            descendants(of: pillControl).compactMap { $0 as? UILabel }.first {
                $0.attributedText?.string == "1 Needs you \u{00B7} 2 Working \u{00B7} 9 Done"
            }
        )
        let attributed = try #require(tallyLabel.attributedText)
        let palette = themeID.palette
        let needsRange = (attributed.string as NSString).range(of: "1 Needs you")
        let workingRange = (attributed.string as NSString).range(of: "2 Working")
        let doneRange = (attributed.string as NSString).range(of: "9 Done")
        #expect(attributed.attribute(.foregroundColor, at: needsRange.location, effectiveRange: nil) as? UIColor == palette.ui.orange)
        #expect(attributed.attribute(.foregroundColor, at: workingRange.location, effectiveRange: nil) as? UIColor == palette.ui.blue)
        #expect(attributed.attribute(.foregroundColor, at: doneRange.location, effectiveRange: nil) as? UIColor == palette.ui.comment)
        #expect(!attributed.string.contains("Failed"))

        // Tallies alongside since and progress visually keep since and progress after the tallies.
        let runningPill = ChatViewPill(
            id: "crew-run", title: "Crew", symbol: "person.2",
            since: Date().addingTimeInterval(-83).timeIntervalSince1970 * 1000,
            progress: 0.42,
            tallies: [PluginScreenTally(title: "Working", value: 2, tone: "accent")]
        )
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: ExtensionSurfaceState(),
            themeID: themeID,
            collapseRequestID: 0,
            chatViews: [runningPill]
        ))
        let runningControl = try #require(
            descendants(of: panel).first { $0.accessibilityIdentifier == "extension-strip-aboveEditor-pill-view-crew-run" }
        )
        let runningSubtitle = try #require(
            descendants(of: runningControl).compactMap { ($0 as? UILabel)?.attributedText?.string }.first {
                $0.contains("2 Working")
            }
        )
        #expect(runningSubtitle.contains("1:23") || runningSubtitle.contains("1:24"), "pill dropped since visually: \(runningSubtitle)")
        #expect(runningSubtitle.contains("42%"), "pill dropped progress visually: \(runningSubtitle)")
    }

    @Test func serverInfoSaysWhatEachChatViewOpensIn() throws {
        guard case .object(var fields) = try Self.fixture().serverInfo else { throw CocoaError(.coderReadCorrupt) }
        fields.merge([
            "name": .string("host"), "version": .string("1.0.0"), "uptime": .number(1), "os": .string("darwin"),
            "arch": .string("arm64"), "hostname": .string("host"), "nodeVersion": .string("v24"),
            "piVersion": .string("1"), "configVersion": .number(2), "identity": .null,
            "stats": .object([
                "workspaceCount": .number(0), "activeSessionCount": .number(0), "totalSessionCount": .number(0),
                "skillCount": .number(0), "modelCount": .number(0),
            ]),
        ]) { current, _ in current }
        let info = try JSONDecoder().decode(ServerInfo.self, from: JSONEncoder().encode(JSONValue.object(fields)))
        let chat = try #require(info.appCapabilities?.pluginChat)
        #expect(chat.map(\.id) == ["example-board", "example-shelf"])
        #expect(chat.map(\.opens) == ["drawer", "pane"])
        #expect(chat.allSatisfy { $0.placement == "chat" && ChatViewSize($0.size) == .regular })
        // A server before chat views lists none.
        fields["chat"] = nil
        let older = try JSONDecoder().decode(ServerInfo.self, from: JSONEncoder().encode(JSONValue.object(fields)))
        #expect(older.appCapabilities?.pluginChat == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func theChatWatchesItsIndexWhileItShowsAndAnEndedIndexHasNoViews() async throws {
        let connection = ServerConnection()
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
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        let index = ChatViewIndex()
        index.follow(connection, sessionId: Self.sessionId, shows: true)
        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition { socket.watched == [ChatViews.indexPage] })
        let watch = try #require(socket.sent.first.flatMap { text in
            try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        })
        #expect(watch["entry"] as? String == ChatViews.indexEntry)
        #expect(watch["scope"] as? String == "session:\(Self.sessionId)")
        let id = try #require(watch["watch"] as? String)

        let value = try JSONEncoder().encode(try #require(try Self.fixture().pages["chatIndex"]))
        socket.yield(#"{"type":"value","watch":"\#(id)","value":\#(String(decoding: value, as: UTF8.self))}"#)
        #expect(await waitForMainActorCondition { index.pills.map(\.id) == ["example-board", "example-shelf"] })

        // A server from before chat views ends the watch `gone`: no views, and no second ask
        // while the chat still shows.
        socket.yield(#"{"type":"ended","watch":"\#(id)","reason":"gone"}"#)
        #expect(await waitForMainActorCondition { index.pills.isEmpty })
        index.follow(connection, sessionId: Self.sessionId, shows: true)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) {
            socket.sent.filter { $0.contains(#""type":"watch""#) }.count == 1
        })

        // Shown again later, it asks again.
        index.follow(connection, sessionId: Self.sessionId, shows: false)
        index.follow(connection, sessionId: Self.sessionId, shows: true)
        #expect(await waitForMainActorCondition {
            factory.sockets.flatMap(\.sent).filter { $0.contains(#""type":"watch""#) }.count == 2
        })
        index.follow(connection, sessionId: Self.sessionId, shows: false)
    }

    @Test("Chat view pills stay reachable while a question is open or folded; ordinary chats without views stay unchanged")
    func chatViewPillsStayReachableWithOpenQuestion() async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        defer { scope.end() }
        let serverId = "sha256:chat-ask-views"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let entry = PluginScreenSidebarEntry(
            id: "oppi.subagents",
            title: "Subagents",
            icon: "person.2",
            order: 1,
            scopes: ["session"],
            at: "chat",
            opens: "drawer"
        )
        connection.serverCapabilities?.pluginChat = [entry]
        let places = ScriptedPlaces(on: connection)
        var session = makeTestSession(id: Self.sessionId, workspaceId: "w")
        session.engine = .durable
        connection.sessionStore.upsert(session)
        try places.set(
            ChatViews.indexEntry,
            ChatViews.indexPage,
            #"""
            {"title":"Chat","sections":[{"id":"views","rows":[{"kind":"item","id":"oppi.subagents","title":"Subagents","symbol":"person.2","link":"oppi://panel?session=\#(Self.sessionId)&id=oppi.subagents","tallies":[{"title":"Needs you","value":1,"tone":"warning"},{"title":"Working","value":1,"tone":"accent"}]}]}]}
            """#
        )

        let chat = ChatViewController(
            sessionId: Self.sessionId,
            connection: connection,
            navigation: root.navigation,
            serverIdHint: serverId,
            workspaceIdHint: "w",
            historyPort: FakeChatSessionHistory()
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            chat.sessionManager.cleanup()
        }

        func visible(_ id: String) -> UIView? {
            func find(_ view: UIView) -> UIView? {
                guard !view.isHidden, view.alpha > 0 else { return nil }
                if view.accessibilityIdentifier == id { return view }
                return view.subviews.lazy.compactMap(find).first
            }
            chat.updatePropertiesIfNeeded()
            chat.footerAbove?.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return find(chat.view)
        }

        let pillId = "extension-strip-aboveEditor-pill-view-\("oppi.subagents".extensionAccessibilityIdentifierComponent)"
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) != nil })

        // An open question arrives: on a regular phone viewport, both the question and the Subagents pill stay visible.
        let ask = AskRequest(
            id: "ask-1",
            sessionId: Self.sessionId,
            questions: [AskQuestion(
                id: "q1",
                question: "Plant the beans now?",
                options: [AskOption(value: "now", label: "Now"), AskOption(value: "later", label: "Later")],
                multiSelect: false
            )],
            allowCustom: true,
            timeout: nil
        )
        _ = connection.askRequestStore.set(ask, for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            visible(AskCard.collapseAccessibilityIdentifier) != nil && visible(pillId) != nil
        })

        // Folding the question keeps the Subagents pill visible beside the folded bar.
        chat.composer.setAskCollapsed(true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            visible(AskCard.collapsedBarAccessibilityIdentifier) != nil && visible(pillId) != nil
        })

        // Expanding the question again hides any open drawer; expanding a drawer folds the open question.
        chat.composer.setAskCollapsed(false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            visible(AskCard.collapseAccessibilityIdentifier) != nil && visible(pillId) != nil
        })
        chat.handleExtensionDrawerExpansion(true, in: .aboveEditor)
        #expect(chat.composer.isAskCollapsed)

        // Tight viewport where the open question leaves no room: pill hides while open, reappears when folded.
        chat.composer.setAskCollapsed(false)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) == nil })
        chat.composer.setAskCollapsed(true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) != nil })

        // Ordinary chat without views: an open or folded question still hides the strip (even with a notify chip).
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        connection.extensionNotifyChipStore.applyWarnings(["Heads up"], sessionId: Self.sessionId)
        try places.set(
            ChatViews.indexEntry,
            ChatViews.indexPage,
            #"{"title":"Chat","sections":[{"id":"views","rows":[]}]}"#
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            chat.chatViews.pills.isEmpty && chat.footerAbove?.isHidden == true
        })
        chat.composer.setAskCollapsed(false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { chat.footerAbove?.isHidden == true })
    }

    @Test("Chat view pills stay hidden while an extension dialog is pending, and a new question hides an open drawer until it is answered")
    func extensionDialogHidesPillsAndNewAskCollapsesOpenDrawer() async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        defer { scope.end() }
        let serverId = "sha256:chat-dialog-drawer"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let entry = PluginScreenSidebarEntry(
            id: "oppi.subagents",
            title: "Subagents",
            icon: "person.2",
            order: 1,
            scopes: ["session"],
            at: "chat",
            opens: "drawer"
        )
        connection.serverCapabilities?.pluginChat = [entry]
        let places = ScriptedPlaces(on: connection)
        var session = makeTestSession(id: Self.sessionId, workspaceId: "w")
        session.engine = .durable
        connection.sessionStore.upsert(session)
        try places.set(
            ChatViews.indexEntry,
            ChatViews.indexPage,
            #"""
            {"title":"Chat","sections":[{"id":"views","rows":[{"kind":"item","id":"oppi.subagents","title":"Subagents","symbol":"person.2","link":"oppi://panel?session=\#(Self.sessionId)&id=oppi.subagents","tallies":[{"title":"Working","value":1,"tone":"accent"}]}]}]}
            """#
        )
        try places.set(
            "oppi.subagents",
            "list",
            #"{"title":"Subagents","sections":[{"id":"s","rows":[{"kind":"value","id":"r","label":"Working","value":"1"}]}]}"#
        )

        let chat = ChatViewController(
            sessionId: Self.sessionId,
            connection: connection,
            navigation: root.navigation,
            serverIdHint: serverId,
            workspaceIdHint: "w",
            historyPort: FakeChatSessionHistory()
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            chat.sessionManager.cleanup()
        }

        func visible(_ id: String) -> UIView? {
            func find(_ view: UIView) -> UIView? {
                guard !view.isHidden, view.alpha > 0 else { return nil }
                if view.accessibilityIdentifier == id { return view }
                return view.subviews.lazy.compactMap(find).first
            }
            chat.updatePropertiesIfNeeded()
            chat.footerAbove?.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return find(chat.view)
        }

        let suffix = "oppi.subagents".extensionAccessibilityIdentifierComponent
        let pillId = "extension-strip-aboveEditor-pill-view-\(suffix)"
        let drawerId = "extension-strip-aboveEditor-drawer-view-\(suffix)"
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) != nil })

        // R3: An extension dialog alone hides chat view pills.
        let dialog = ExtensionUIRequest(id: "dlg-1", sessionId: Self.sessionId, method: "confirm", title: "Confirm")
        connection.extensionDialogs.enqueue(dialog, for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) == nil })

        // R3: An extension dialog together with an Ask card (open or folded) still hides chat view pills.
        let ask1 = AskRequest(
            id: "ask-dialog-1",
            sessionId: Self.sessionId,
            questions: [AskQuestion(
                id: "q1",
                question: "Continue?",
                options: [AskOption(value: "yes", label: "Yes")],
                multiSelect: false
            )],
            allowCustom: false,
            timeout: nil
        )
        _ = connection.askRequestStore.set(ask1, for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) == nil })
        chat.composer.setAskCollapsed(true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) == nil })

        // Clearing the dialog restores the pill alongside the Ask card; clearing the Ask leaves just the pill.
        _ = connection.extensionDialogs.remove(id: dialog.id)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) != nil })
        connection.askRequestStore.remove(for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(pillId) != nil })

        // R4: Open the chat view drawer, then deliver a new Ask request — the question takes its place.
        let pill = try #require(visible(pillId) as? UIControl)
        pill.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(drawerId) != nil })
        let ask2 = AskRequest(
            id: "ask-new-2",
            sessionId: Self.sessionId,
            questions: [AskQuestion(
                id: "q2",
                question: "Approve harvest?",
                options: [AskOption(value: "yes", label: "Yes")],
                multiSelect: false
            )],
            allowCustom: false,
            timeout: nil
        )
        _ = connection.askRequestStore.set(ask2, for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            visible(AskCard.collapseAccessibilityIdentifier) != nil && visible(drawerId) == nil
        })
        connection.askRequestStore.remove(for: Self.sessionId)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { visible(drawerId) != nil }, "answered, the drawer is back")
    }
}
