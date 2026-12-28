import Foundation
import os
import Testing
@testable import Oppi

/// What one chat has made, as its server lists it now, and which of it came since somebody last looked.
@Suite("Chat made things", .serialized)
@MainActor
struct ChatMadeThingsTests {
    private nonisolated static let server = "sha256:test-url-protocol"

    private nonisolated static func link(_ id: String) -> String {
        "oppi://thing/\(id)?server=\(server)"
    }

    private static func card(_ id: String, title: String? = nil) -> ThingCard {
        ThingCard(title: title ?? id, symbol: "doc.text", type: "Document", link: link(id))
    }

    private struct Answer: Encodable {
        let things: [ThingCard]
    }

    private static func json(_ cards: [ThingCard]) throws -> String {
        String(decoding: try JSONEncoder().encode(Answer(things: cards)), as: UTF8.self)
    }

    /// What the server answers, when, and how often it was asked.
    private final class Stub: @unchecked Sendable {
        struct State {
            var reply: Result<(status: Int, json: String), URLError> = .success((200, #"{"things":[]}"#))
            var delay: TimeInterval = 0
            var asks = 0
            var finished = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var reply: Result<(status: Int, json: String), URLError> {
            get { state.withLock { $0.reply } }
            set { state.withLock { $0.reply = newValue } }
        }

        var delay: TimeInterval {
            get { state.withLock { $0.delay } }
            set { state.withLock { $0.delay = newValue } }
        }

        var asks: Int { state.withLock { $0.asks } }
        var finished: Int { state.withLock { $0.finished } }

        func scope() -> TestURLProtocol.RouteScope {
            TestURLProtocol.routeScope { [self] request in
                let (reply, delay) = state.withLock { state -> (Result<(status: Int, json: String), URLError>, TimeInterval) in
                    state.asks += 1
                    return (state.reply, state.delay)
                }
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                defer { state.withLock { $0.finished += 1 } }
                switch reply {
                case .success((let status, let json)):
                    return try mockJSONResponse(status: status, json: json, for: request)
                case .failure(let error):
                    throw error
                }
            }
        }
    }

    @Test func firstAnswerHasNoUnseen() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b) = (Self.card("a"), Self.card("b"))
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        #expect(made.unseen.isEmpty)
    }

    @Test func aLaterAnswerMarksOnlyWhatCameSinceUnseen() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b, c) = (Self.card("a"), Self.card("b"), Self.card("c"))
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        stub.reply = .success((200, try Self.json([a, b, c])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b, c] })
        #expect(made.unseen == [c.link])
    }

    /// The motion is for what comes while the chat is here, and each has it once.
    @Test func arrivalsAreWhatCameSinceTheFirstAnswerAndAreTakenOnce() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b) = (Self.card("a"), Self.card("b", title: "Harvest board"))
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        #expect(made.news.isEmpty && made.takeArrivals().isEmpty)
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        #expect(made.news.map(\.title) == ["Harvest board"] && made.news.map(\.kind) == ["Document"])
        #expect(made.takeArrivals() == made.news)
        #expect(made.takeArrivals().isEmpty)
        #expect(made.news.count == 1, "new until it is opened")
        made.markSeen(try #require(made.news.first))
        #expect(made.news.isEmpty)
    }

    @Test func aViewTheChatDidNotHaveBeforeIsNewAndOneThatComesBackIsNot() throws {
        func view(_ name: String) throws -> PluginScreenSidebarEntry {
            try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(
                #"{"id":"acme.\#(name)","title":"\#(name)","icon":"calendar","order":0,"scopes":["workspace"]}"#.utf8
            ))
        }
        let made = ChatMadeThings()
        let (almanac, tides) = (try view("Almanac"), try view("Tides"))
        made.list(views: [almanac])
        #expect(made.news.isEmpty)
        made.list(views: [almanac, tides])
        #expect(made.news.map(\.title) == ["Tides"] && made.takeArrivals().map(\.title) == ["Tides"])
        made.list(views: [])
        #expect(made.news.isEmpty, "gone with its plugin")
        made.markSeen()
        made.list(views: [almanac, tides])
        #expect(made.news.isEmpty)
        // A lock takes every name away, and what is there after it is the first list again.
        made.list(views: [almanac])
        made.clear()
        #expect(made.views.isEmpty)
        made.list(views: [tides, almanac])
        #expect(made.news.isEmpty)
    }

    @Test func markSeenEmptiesUnseen() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b) = (Self.card("a"), Self.card("b"))
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.unseen == [b.link] })
        made.markSeen()
        #expect(made.unseen.isEmpty)
        #expect(made.things == [a, b])
    }

    @Test func aThingGoneLeavesBothThingsAndUnseen() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b, c) = (Self.card("a"), Self.card("b"), Self.card("c"))
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        stub.reply = .success((200, try Self.json([a, b, c])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.unseen == [c.link] })
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        #expect(made.unseen.isEmpty)
    }

    @Test func aRefusalGivesNoneAndTheNextAnswerIsAFirstOne() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b) = (Self.card("a"), Self.card("b"))
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        stub.reply = .success((503, #"{"error":"Unavailable"}"#))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things.isEmpty })
        #expect(made.unseen.isEmpty)
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        #expect(made.unseen.isEmpty)
    }

    @Test func a404GivesNone() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let a = Self.card("a")
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        stub.reply = .success((404, #"{"error":"This isn't there, or you can't see it."}"#))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things.isEmpty })
        #expect(made.unseen.isEmpty)
    }

    @Test func aTimeoutKeepsWhatWasThere() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let a = Self.card("a")
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        stub.reply = .failure(URLError(.timedOut))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stub.finished >= 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(made.things == [a])
        #expect(made.unseen.isEmpty)
    }

    @Test func aRowWhoseLinkIsNotAThingOfThisServerIsLeftOut() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let good = Self.card("a")
        let web = ThingCard(title: "Site", symbol: "globe", type: "Link", link: "https://example.com/plan")
        let bare = ThingCard(title: "Bare", symbol: "doc.text", type: "Document", link: "oppi://thing/bare")
        let foreign = ThingCard(title: "Foreign", symbol: "doc.text", type: "Document", link: "oppi://thing/other?server=sha256:other")
        stub.reply = .success((200, try Self.json([good, web, bare, foreign])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [good] })
        #expect(made.unseen.isEmpty)
    }

    @Test func changingSessionOrServerClearsBeforeTheAnswerAndAnUnreachableOneWritesNothing() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let a = Self.card("a")
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        // Another session, whose server can't be reached: what s1 had is gone at once.
        stub.reply = .failure(URLError(.timedOut))
        made.load("s2", on: Self.server, api: api, offered: true)
        #expect(made.things.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stub.finished >= 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(made.things.isEmpty)
        #expect(made.unseen.isEmpty)
        // Back on s1 while it answers.
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        // Another server for the same session, unreachable: likewise.
        let other = makeTestURLProtocolClient()
        stub.reply = .failure(URLError(.timedOut))
        made.load("s1", on: "sha256:other", api: other, offered: true)
        #expect(made.things.isEmpty)
        #expect(made.unseen.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stub.finished >= 4 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(made.things.isEmpty)
    }

    @Test func offeredFalseClearsAndAsksNothing() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let (a, b) = (Self.card("a"), Self.card("b"))
        made.load("s1", on: Self.server, api: api, offered: false)
        made.load("s1", on: Self.server, api: nil, offered: true)
        #expect(stub.asks == 0)
        stub.reply = .success((200, try Self.json([a, b])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a, b] })
        let asks = stub.asks
        made.load("s1", on: Self.server, api: api, offered: false)
        #expect(made.things.isEmpty)
        #expect(made.unseen.isEmpty)
        #expect(stub.asks == asks)
        // The first answer came and went with the clear: what comes next is seen at once.
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { made.things == [a] })
        #expect(made.unseen.isEmpty)
    }

    @Test func clearCancelsACallStillRunningSoItWritesNothing() async throws {
        let stub = Stub()
        let scope = stub.scope()
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        let made = ChatMadeThings()
        let a = Self.card("a")
        stub.delay = 0.3
        stub.reply = .success((200, try Self.json([a])))
        made.load("s1", on: Self.server, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { stub.asks == 1 })
        made.load("s1", on: Self.server, api: api, offered: false)
        #expect(made.things.isEmpty)
        try await Task.sleep(for: .milliseconds(500))
        #expect(made.things.isEmpty)
        #expect(made.unseen.isEmpty)
    }
}
