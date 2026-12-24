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

    private func makeStream(factory: ScriptedScreenSocketFactory, timing: PluginScreenStream.Timing = fast) -> PluginScreenStream {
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
