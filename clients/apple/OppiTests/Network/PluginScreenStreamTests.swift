import Foundation
import Testing
@testable import Oppi

/// The plugin screens' socket on a network that drops it without a close: such a socket never
/// fails its read, so the stream finds it out by ping or by a failed send, replaces it, and sends
/// every watch again; backgrounding closes it and the foreground reopens it; and a result that
/// never comes neither hangs its `act` nor keeps the socket open. `.timeLimit` is a hang guard.
@Suite("PluginScreenStream", .serialized)
@MainActor
struct PluginScreenStreamTests {
    private static let fast = PluginScreenStream.Timing(
        pingInterval: .seconds(60),
        pingTimeout: .milliseconds(100),
        actDeadline: .seconds(60),
        backoff: [.milliseconds(10)]
    )

    private func makeStream(
        factory: ScriptedScreenSocketFactory, timing: PluginScreenStream.Timing = fast,
        aiSharing: AISharingGate? = AISharingGate(serverId: "sha256:screens")
    ) -> PluginScreenStream {
        let endpoint = PluginScreenStream.Endpoint(
            url: URL(string: "wss://127.0.0.1:7749/screens/stream")!,
            token: { "test-token" },
            renewer: nil,
            tlsCertFingerprint: nil,
            tlsServerName: nil,
            tunnelRoute: .direct
        )
        return PluginScreenStream(
            endpoint: { endpoint },
            aiSharing: { aiSharing },
            timing: timing,
            webSocketFactory: factory.makeTransport
        )
    }

    private func watch(_ stream: PluginScreenStream, page: String, into received: Received) -> String {
        stream.watch(entry: "test.entry", scope: "server", page: page) { received.messages.append($0) }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSocketThatStopsAnsweringPingsIsReplacedAndEveryWatchIsSentAgain() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.withhold, .succeed])
        var timing = Self.fast
        timing.pingInterval = .milliseconds(50)
        let stream = makeStream(factory: factory, timing: timing)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let add = watch(stream, page: "add", into: received)

        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.watched == ["add", "list"] }, "\(first.sent) sockets \(factory.sockets.count)")
        // The network dropped it: no read fails, only the keepalive's pong never comes.
        let second = try await factory.socket(1)
        #expect(first.isCanceled)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["add", "list"] }, "\(second.sent) sockets \(factory.sockets.count)")

        second.yield(#"{"type":"value","watch":"\#(list)","value":{"title":"MCP Servers","sections":[]}}"#)
        #expect(await waitForMainActorCondition { received.messages.count == 1 })
        stream.unwatch(list)
        stream.unwatch(add)
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewWatchOnASocketThatStoppedAnsweringReconnects() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed, .succeed])
        let stream = makeStream(factory: factory)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.watched == ["list"] }, "\(first.sent) sockets \(factory.sockets.count)")

        // Its pongs stop; the next screen's watch must not be lost on it.
        first.ping = .withhold
        let detail = watch(stream, page: "server/echo", into: received)
        let second = try await factory.socket(1)
        #expect(first.isCanceled)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["list", "server/echo"] }, "\(second.sent) sockets \(factory.sockets.count)")
        stream.unwatch(list)
        stream.unwatch(detail)
    }

    @Test(.timeLimit(.minutes(1)))
    func personOpenedPagesAlwaysPingWhileCoalescedListWatchesShareAPing() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        let stream = makeStream(factory: factory)
        let received = Received()
        let first = watch(stream, page: "first", into: received)
        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { socket.watched == ["first"] })
        let baselinePings = socket.pingCount

        // Coalesced watches (list tallies) share a single ping within the 5 s window.
        let listWatches = (0..<5).map { index in
            stream.watch(entry: "oppi.chat", scope: "session:s-\(index)", page: "list", coalescePing: true) {
                received.messages.append($0)
            }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { socket.pingCount == baselinePings + 1 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(socket.pingCount == baselinePings + 1)

        // A page opened by a person (default coalescePing: false) always checks the socket immediately.
        let opened = watch(stream, page: "detail", into: received)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { socket.pingCount == baselinePings + 2 })

        stream.unwatch(first)
        stream.unwatch(opened)
        for id in listWatches { stream.unwatch(id) }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedSendReplacesTheSocketInsteadOfLosingTheWatch() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed, .succeed])
        let stream = makeStream(factory: factory)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.watched == ["list"] }, "\(first.sent) sockets \(factory.sockets.count)")

        first.sendFails = true
        let add = watch(stream, page: "add", into: received)
        let second = try await factory.socket(1)
        #expect(first.isCanceled)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["add", "list"] }, "\(second.sent) sockets \(factory.sockets.count)")
        stream.unwatch(list)
        stream.unwatch(add)
    }

    @Test(.timeLimit(.minutes(1)))
    func backgroundClosesTheSocketAndForegroundWatchesAgain() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed, .succeed])
        let stream = makeStream(factory: factory)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.watched == ["list"] }, "\(first.sent) sockets \(factory.sockets.count)")

        stream.prepareForBackground()
        #expect(first.closeCode == .goingAway)
        // Suspended: no new socket, whatever the backoff says.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) { factory.sockets.count == 1 })

        stream.resume()
        let second = try await factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["list"] }, "\(second.sent) sockets \(factory.sockets.count)")
        stream.unwatch(list)
    }

    @Test(.timeLimit(.minutes(1)))
    func anActWhoseResultNeverComesFailsAtItsDeadlineAndFreesTheSocket() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        var timing = Self.fast
        timing.actDeadline = .milliseconds(150)
        let stream = makeStream(factory: factory, timing: timing)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let socket = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.watched == ["list"] }, "\(socket.sent) sockets \(factory.sockets.count)")

        let act = Task { await stream.act(watch: list, action: "refresh", row: nil, values: nil) }
        #expect(await waitForMainActorCondition { socket.sent.contains { $0.contains(#""type":"act""#) } })
        // The page goes while its result is due: the socket waits for it, but not forever.
        stream.unwatch(list)
        #expect(!socket.isCanceled)
        let result = await act.value
        #expect(!result.ok)
        #expect(result.message == "The server did not answer. Try again.")
        #expect(socket.isCanceled, "nothing watches and no result is due: the socket closes")
    }

    /// The value of page `watch`, and the refusal of a call, as a Pi Roam's Inbox sends them.
    private static func page(_ watch: String) -> String {
        #"{"type":"value","watch":"\#(watch)","value":{"title":"Question","sections":[]}}"#
    }

    private static func refusal(_ call: String) -> String {
        #"{"type":"result","call":"\#(call)","ok":false,"message":"No","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab","host":"b.example.com","destination":{"kind":"cloud","name":"Lab"}}}"#
    }

    private static func answer(_ stream: PluginScreenStream, _ watch: String, willAsk: (@MainActor () -> Void)? = nil) async -> PluginScreenStream.Result {
        await stream.act(
            watch: watch, action: "submit", row: nil,
            values: [PluginScreenValue(field: "answer", value: .string("The left bed"))], willAsk: willAsk
        )
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aRefusedActionAsksAndGoesAgainOnlyAfterAYes(allows: Bool) async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        var asked: [AISharingConsent.Recipient] = []
        var told = 0
        let stream = makeStream(factory: factory, aiSharing: AISharingGate(serverId: "sha256:screens") { recipient in
            #expect(told == 1, "the page learns of the question before it shows")
            asked.append(recipient)
            return allows
        })
        let watch = watch(stream, page: "answer:r1", into: Received())
        let socket = try await factory.socket(0)
        socket.yield(Self.page(watch))

        let act = Task { await Self.answer(stream, watch) { told += 1 } }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == 1 })
        socket.yield(Self.refusal(try #require(socket.acts.first?["call"] as? String)))
        if allows {
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == 2 })
            socket.yield(#"{"type":"result","call":"\#(try #require(socket.acts.last?["call"] as? String))","ok":true,"nav":{"kind":"pop"}}"#)
        }
        let result = await act.value
        #expect(result.ok == allows)
        #expect(result.nav == (allows ? PluginScreenNav(kind: "pop") : nil))
        #expect(allows || result.message?.contains("Nothing was sent") == true)
        #expect(asked.map(\.name) == ["Lab"] && asked.first?.hosts == ["b.example.com"])
        #expect(socket.acts.count == (allows ? 2 : 1))
        for sent in socket.acts {
            #expect(sent["sharing"] is [String: Any])
            #expect((sent["values"] as? [[String: String]]) == [["field": "answer", "value": "The left bed"]])
        }
        stream.unwatch(watch)
    }

    /// A server that keeps refusing what was just allowed is not answered without end.
    @Test(.timeLimit(.minutes(1)))
    func anActionRefusedAgainAfterAYesStops() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        let stream = makeStream(factory: factory, aiSharing: AISharingGate(serverId: "sha256:screens") { _ in true })
        let watch = watch(stream, page: "answer:r1", into: Received())
        let socket = try await factory.socket(0)
        socket.yield(Self.page(watch))
        let act = Task { await Self.answer(stream, watch) }
        for count in 1 ... 2 {
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == count })
            socket.yield(Self.refusal(try #require(socket.acts.last?["call"] as? String)))
        }
        let result = await act.value
        #expect(!result.ok)
        #expect(socket.acts.count == 2)
        stream.unwatch(watch)
    }

    /// Answered on the computer while the app asked: the yes sends nothing, and says why.
    @Test(.timeLimit(.minutes(1)))
    func anAnswerAllowedAfterItsPageEndedSaysThatNobodyWaits() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        var question: CheckedContinuation<Bool, Never>?
        let stream = makeStream(factory: factory, aiSharing: AISharingGate(serverId: "sha256:screens") { _ in
            await withCheckedContinuation { question = $0 }
        })
        let watch = watch(stream, page: "answer:r1", into: Received())
        // Another page keeps the socket open.
        let other = self.watch(stream, page: "list", into: Received())
        let socket = try await factory.socket(0)
        socket.yield(Self.page(watch))
        let act = Task { await Self.answer(stream, watch) }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == 1 })
        socket.yield(Self.refusal(try #require(socket.acts.first?["call"] as? String)))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { question != nil })
        socket.yield(#"{"type":"ended","watch":"\#(watch)","reason":"gone"}"#)
        // Read before the yes, which only then finds the page gone.
        try await Task.sleep(for: .milliseconds(200))
        try #require(question).resume(returning: true)
        let result = await act.value
        #expect(result == .init(ok: false, message: "This question no longer waits for you. Nothing was sent."))
        #expect(socket.acts.count == 1)
        stream.unwatch(other)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAnswerAllowedAfterTheAppWasAwayGoesOnceItsPageIsBack() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed, .succeed])
        var question: CheckedContinuation<Bool, Never>?
        let stream = makeStream(factory: factory, aiSharing: AISharingGate(serverId: "sha256:screens") { _ in
            await withCheckedContinuation { question = $0 }
        })
        let watch = watch(stream, page: "answer:r1", into: Received())
        let first = try await factory.socket(0)
        first.yield(Self.page(watch))
        let act = Task { await Self.answer(stream, watch) }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.acts.count == 1 })
        first.yield(Self.refusal(try #require(first.acts.first?["call"] as? String)))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { question != nil })

        stream.prepareForBackground()
        stream.resume()
        try #require(question).resume(returning: true)
        let second = try await factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["answer:r1"] })
        // The server knows no button of a page it has not sent yet.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) { second.acts.isEmpty })
        second.yield(Self.page(watch))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.acts.count == 1 })
        second.yield(#"{"type":"result","call":"\#(try #require(second.acts.first?["call"] as? String))","ok":true}"#)
        #expect(await act.value.ok)
        stream.unwatch(watch)
    }

    @Test(.timeLimit(.minutes(1)))
    func noActionGoesWithoutThisDevicesPermissions() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed])
        let stream = makeStream(factory: factory, aiSharing: nil)
        let watch = watch(stream, page: "answer:r1", into: Received())
        let socket = try await factory.socket(0)
        let result = await Self.answer(stream, watch)
        #expect(!result.ok && result.message == AISharingMissingError().errorDescription)
        #expect(socket.acts.isEmpty)
        stream.unwatch(watch)
    }

    @Test func aFailureRunWritesOneWarningAndOneRecoveryEntry() {
        var log = PluginScreenStream.AttemptLog()

        // Offline at the backoff cap: every attempt fails the same way, one line is enough.
        let offline = (0 ..< 5).compactMap { _ in log.record(opened: false) }
        #expect(offline == [.failure])

        // The first frame after the run is the one recovery entry; a later run logs again.
        #expect(log.record(opened: true) == .recovered)
        #expect(log.record(opened: true) == nil)
        #expect(log.record(opened: false) == .failure)
    }

    @Test(.timeLimit(.minutes(1)))
    func reconnectReplacesTheSocketAndKeepsTheWatches() async throws {
        let factory = ScriptedScreenSocketFactory(pings: [.succeed, .succeed])
        let stream = makeStream(factory: factory)
        let received = Received()
        let list = watch(stream, page: "list", into: received)
        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { first.watched == ["list"] }, "\(first.sent) sockets \(factory.sockets.count)")

        stream.reconnect()
        let second = try await factory.socket(1)
        #expect(first.isCanceled)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { second.watched == ["list"] }, "\(second.sent) sockets \(factory.sockets.count)")
        stream.unwatch(list)
    }
}

@MainActor
private final class Received {
    var messages: [PluginScreenServerMessage] = []
}

enum ScriptedPing {
    case succeed
    case withhold
}

@MainActor
/// The stream's sockets, scripted; `PluginScreenRunningWorkTests` drives a page over one too.
final class ScriptedScreenSocketFactory {
    private(set) var requests: [URLRequest] = []
    private(set) var sockets: [ScriptedScreenSocket] = []
    private var pings: [ScriptedPing]

    init(pings: [ScriptedPing]) {
        self.pings = pings
    }

    func makeTransport(for request: URLRequest) -> PersistentWebSocketTransport {
        let socket = ScriptedScreenSocket(ping: pings.isEmpty ? .succeed : pings.removeFirst())
        requests.append(request)
        sockets.append(socket)
        return socket.transport
    }

    /// The request the stream opened at `index`, once it has opened it.
    func request(_ index: Int) async throws -> URLRequest {
        let opened = await waitForMainActorCondition(timeout: .seconds(5)) { requests.count > index }
        try #require(opened, "socket \(index) never opened: \(requests.compactMap(\.url?.absoluteString))")
        return requests[index]
    }

    /// The socket the stream opened at `index`, once it has opened it.
    func socket(_ index: Int) async throws -> ScriptedScreenSocket {
        let opened = await waitForMainActorCondition(timeout: .seconds(5)) { sockets.count > index }
        try #require(opened, "socket \(index) never opened")
        return sockets[index]
    }
}

/// A socket whose read never fails by itself, as one the network dropped: only `cancel` ends it.
@MainActor
final class ScriptedScreenSocket {
    typealias Message = URLSessionWebSocketTask.Message

    var ping: ScriptedPing
    var sendFails = false
    private(set) var pingCount = 0
    private(set) var sent: [String] = []
    private(set) var closeCode: URLSessionWebSocketTask.CloseCode?
    private var queued: [Message] = []
    private var pendingReceive: CheckedContinuation<Message, Error>?

    init(ping: ScriptedPing) {
        self.ping = ping
    }

    var isCanceled: Bool { closeCode != nil }

    /// The pages watched on this socket, sorted.
    var watched: [String] {
        sent.compactMap { text in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["type"] as? String == "watch" else { return nil }
            return object["page"] as? String
        }.sorted()
    }

    /// The actions sent on this socket.
    var acts: [[String: Any]] {
        sent.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.filter { $0["type"] as? String == "act" }
    }

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        // Isolated on purpose: the stream calls `send` from its own tasks, and this fake's arrays
        // must only change on the main actor.
        send: { @MainActor [weak self] message in
            guard let self else { throw CancellationError() }
            try self.record(message)
        },
        sendPing: { [weak self] handler in
            self?.pingCount += 1
            if self?.ping == .succeed { handler(nil) }
        },
        cancel: { [weak self] code, _ in self?.cancel(code) },
        response: { nil },
        closeCode: { [weak self] in self?.closeCode ?? .invalid }
    )

    private func record(_ message: Message) throws {
        if sendFails { throw URLError(.networkConnectionLost) }
        if case .string(let text) = message { sent.append(text) }
    }

    func yield(_ text: String) {
        if let pendingReceive {
            self.pendingReceive = nil
            pendingReceive.resume(returning: .string(text))
        } else {
            queued.append(.string(text))
        }
    }

    private func receive() async throws -> Message {
        if closeCode != nil { throw CancellationError() }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { pendingReceive = $0 }
    }

    private func cancel(_ code: URLSessionWebSocketTask.CloseCode) {
        guard closeCode == nil else { return }
        closeCode = code
        pendingReceive?.resume(throwing: CancellationError())
        pendingReceive = nil
    }
}
