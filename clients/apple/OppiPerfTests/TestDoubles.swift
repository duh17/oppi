import Foundation
@testable import Oppi

/// Shared URLProtocol test double for intercepting URLSession traffic.
/// Configure per-test via `TestURLProtocol.handler`.
class TestURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Data, HTTPURLResponse))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class ScriptedStreamFactory {
    private(set) var streamsCreated = 0
    private var continuations: [AsyncStream<ServerMessage>.Continuation] = []

    func makeStream() -> AsyncStream<ServerMessage> {
        let index = streamsCreated
        streamsCreated += 1

        return AsyncStream { continuation in
            if index < self.continuations.count {
                self.continuations[index] = continuation
            } else {
                self.continuations.append(continuation)
            }
        }
    }

    func yield(index: Int, message: ServerMessage) {
        guard continuations.indices.contains(index) else { return }
        continuations[index].yield(message)
    }

    func finish(index: Int) {
        guard continuations.indices.contains(index) else { return }
        continuations[index].finish()
    }

    func waitForCreated(_ expected: Int, timeoutMs: Int = 1_000) async -> Bool {
        let attempts = max(1, timeoutMs / 20)
        for _ in 0..<attempts {
            if streamsCreated >= expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// The history a benchmarked `ChatSessionManager` reads: a scripted cache and latest
/// trace. A trimmed copy of `OppiTests/Support/FakeChatSessionHistory.swift`, because
/// this target compiles its own test doubles.
@MainActor
final class FakeChatSessionHistory: ChatSessionHistoryPort {
    var cachedTrace: ChatSessionCachedTrace?
    /// Answers each latest-trace fetch; nil means there is no remote history.
    var latestTrace: (() async throws -> ChatSessionTraceSnapshot)?

    var canFetchRemoteHistory: Bool { latestTrace != nil }
    var canFetchCatchUp: Bool { false }

    /// A cached timeline of `events`, the way the timeline cache stores one.
    func cache(_ events: [TraceEvent]) {
        cachedTrace = ChatSessionCachedTrace(
            eventCount: events.count,
            lastEventId: events.last?.id,
            events: events,
            page: nil
        )
    }

    func loadCachedTrace(sessionId: String) async -> ChatSessionCachedTrace? {
        // Like the app's cache read, which crosses to the timeline cache's actor.
        await Task.yield()
        return cachedTrace
    }

    func saveCachedTrace(sessionId: String, events: [TraceEvent], page: TracePageMetadata?) async {}

    func fetchLatestTrace(
        scope: SessionRouteScope,
        sessionId: String,
        previewBytes: Int
    ) async throws -> ChatSessionTraceSnapshot {
        guard let latestTrace else { throw URLError(.notConnectedToInternet) }
        return try await latestTrace()
    }

    func fetchOlderTracePage(
        scope: SessionRouteScope,
        sessionId: String,
        cursor: String,
        targetEvents: Int?,
        previewBytes: Int
    ) async throws -> ChatSessionTraceSnapshot {
        throw URLError(.unsupportedURL)
    }

    func fetchCatchUp(
        scope: SessionRouteScope,
        sessionId: String,
        since: Int
    ) async throws -> ChatSessionCatchUpResponse {
        throw URLError(.unsupportedURL)
    }
}

actor MessageCounter {
    private var value = 0

    func increment() {
        value += 1
    }

    func count() -> Int {
        value
    }
}
