import DictationCore
import DictationRemote
import Foundation
import Synchronization

/// A dictation server with its key: what one take or check connects to.
struct DictationServerTarget: Sendable {
    let server: DictationServer
    let key: String?
    /// Words to expect; the kit leaves out those the API refuses (with `<`, `>` or a line break).
    var keywords: [String] = []
    var tailnet: RexTailnetGate = .device

    /// The server over a URLSession of its own, which the holder ends.
    struct Connection {
        let server: TranscriptionServer
        /// The same without keywords, for when it refuses them; nil when none are sent.
        let withoutKeywords: TranscriptionServer?
        let session: URLSession
    }

    struct Check: Equatable {
        /// Empty when the server has no list.
        var models: [String] = []
        /// Why it takes no live session. The list still counts: a missing model is chosen from it.
        var problem: DictationServerProblem?
        /// It works, but only without keywords.
        var refusesKeywords = false
    }

    /// The server over a URLSession of its own. It goes through the in-app tunnel that serves the
    /// host, whose route is read when a session is built: when that is Oppi's own Tailscale and it
    /// is stopped, this starts it and waits, as an open of Rex does. The session keeps no cache or
    /// cookies. The kit sends the key with each request to this address and refuses every redirect.
    func connect(tailnetWait: Duration = .seconds(10)) async throws -> Connection {
        if TunnelRoute.routes(host: server.name), await !tailnet.ready(tailnetWait) {
            try Task.checkCancellation()
            throw DictationServerProblem.unreachable
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        TunnelRoute.apply(to: configuration, route: .forHost(server.name))
        let session = URLSession(configuration: configuration)
        func make(_ keywords: [String]) throws -> TranscriptionServer {
            try TranscriptionServer(
                baseURL: server.url,
                apiKey: key,
                model: server.model,
                recordingModel: server.recordingModel,
                keywords: keywords,
                session: session
            )
        }
        let full = try make(keywords)
        return Connection(
            server: full, withoutKeywords: full.keywords.isEmpty ? nil : try make([]), session: session
        )
    }

    /// A live session over `connection`, whose URLSession ends with it. A transport can start a
    /// request until it is released, and starting one on an ended session stops the app, so its
    /// release is what ends the session: the clock is the one object it owns from here for as long
    /// as it lives, and both transports share it. `onKeywordsRefused`: it started without them.
    static func live(
        _ connection: Connection, clock: any DictationClock = SystemDictationClock(),
        onKeywordsRefused: @escaping @Sendable () async -> Void = {}
    ) -> any DictationTransport {
        let clock = SessionEndingClock(base: clock, session: connection.session)
        let live = RealtimeTranscriptionTransport(server: connection.server, clock: clock)
        guard let plain = connection.withoutKeywords else { return live }
        return KeywordFallbackTransport(
            withKeywords: live,
            plain: RealtimeTranscriptionTransport(server: plain, clock: clock),
            onRefused: onKeywordsRefused
        )
    }

    private final class SessionEndingClock: DictationClock {
        private let base: any DictationClock
        private let session: URLSession

        init(base: any DictationClock, session: URLSession) {
            self.base = base
            self.session = session
        }

        deinit { session.finishTasksAndInvalidate() }

        var now: ContinuousClock.Instant { base.now }
        func sleep(until deadline: ContinuousClock.Instant) async throws { try await base.sleep(until: deadline) }
    }

    /// Opens a live session as a take does and closes it without sending audio, which is the only
    /// way to know that dictation works.
    func check() async throws -> Check {
        let connection = try await connect()
        let refused = Mutex(false)
        let transport = Self.live(connection) { refused.withLock { $0 = true } }
        defer { transport.cancel() }
        var check = Check()
        do {
            check.models = try await connection.server.models() ?? []
        } catch let error as TranscriptionServerError {
            // Without an answer there is no use in waiting for a session. Any other refusal can
            // be about the list alone, so the session decides.
            if case .unreachable = error { throw error }
        }
        do {
            try await Self.open(transport)
        } catch {
            try Task.checkCancellation()
            check.problem = DictationServerProblem(error)
        }
        check.refusesKeywords = refused.withLock { $0 }
        return check
    }

    /// Returns once the server took the session.
    private static func open(_ transport: any DictationTransport) async throws {
        try await withTaskCancellationHandler {
            let started = ContinuousClock.now
            _ = try await transport.start(vocabulary: [], language: nil)
            // `start` also returns after 1 s without a session, and the transport then gives up
            // within 10 s of the start: no loss by then means the server took it.
            guard started.duration(to: .now) >= .milliseconds(900) else { return }
            let end = Task {
                try await Task.sleep(until: started.advanced(by: .seconds(11)))
                transport.cancel()
            }
            defer { end.cancel() }
            for await event in transport.updates {
                if case .engineLost(let error) = event { throw error }
            }
        } onCancel: {
            transport.cancel()
        }
        try Task.checkCancellation()
    }
}
