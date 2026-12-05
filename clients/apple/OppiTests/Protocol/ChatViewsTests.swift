import Foundation
import Testing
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
                    tlsServerName: nil, tailnetRoute: .direct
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
}
