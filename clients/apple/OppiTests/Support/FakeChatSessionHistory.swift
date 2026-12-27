import Foundation
@testable import Oppi

/// The history a `ChatSessionManager` under test reads, passed as `historyPort:`. Its cached
/// timeline, latest trace, and catch-up are what the test scripts here, never a server or the
/// shared `TimelineCache`, so the manager's own load, apply, and repair code runs on them.
///
/// Unscripted it has no remote history, like a connection without an API client: a history
/// reload applies nothing, `forceHistoryReload()` returns false, and catch-up fails.
@MainActor
final class FakeChatSessionHistory: ChatSessionHistoryPort {
    /// What the next cache load returns. A save replaces it, as the timeline cache does.
    var cachedTrace: ChatSessionCachedTrace?
    /// Every trace saved to the cache, oldest first.
    private(set) var savedTraces: [[TraceEvent]] = []

    /// Answers each latest-trace fetch; nil means there is no remote history.
    var latestTrace: (() async throws -> ChatSessionTraceSnapshot)?
    /// Latest-trace fetches started, counting ones that then failed or were cancelled.
    private(set) var latestTraceFetches = 0

    /// Answers each older page from its cursor; nil fails the request.
    var olderTrace: ((_ cursor: String) async throws -> ChatSessionTraceSnapshot)?
    /// The cursor of each older page asked for.
    private(set) var olderCursors: [String] = []

    /// Answers each catch-up from its `since` cursor; nil means there is no catch-up.
    var catchUp: ((_ since: Int) async throws -> ChatSessionCatchUpResponse)?
    /// The `since` cursor of each catch-up asked for.
    private(set) var catchUpRequests: [Int] = []

    var canFetchRemoteHistory: Bool { latestTrace != nil }
    var canFetchCatchUp: Bool { catchUp != nil }

    /// A cached timeline of `events`, the way the timeline cache stores one.
    func cache(_ events: [TraceEvent]) {
        cachedTrace = ChatSessionCachedTrace(
            eventCount: events.count,
            lastEventId: events.last?.id,
            events: events,
            page: nil
        )
    }

    /// Answers every latest-trace fetch with `session` and `trace`, unpaged.
    func serveLatestTrace(session: Session, trace: [TraceEvent] = []) {
        latestTrace = { ChatSessionTraceSnapshot(session: session, trace: trace, page: nil) }
    }

    func loadCachedTrace(sessionId: String) async -> ChatSessionCachedTrace? {
        // The app's cache read crosses to the timeline cache's actor, so it always suspends,
        // and main-actor work already queued (a socket frame waiting to be parked for this
        // chat) runs first. Returning without a suspension let the connect loop attach first
        // and reopen the socket over that frame.
        await Task.yield()
        return cachedTrace
    }

    func saveCachedTrace(sessionId: String, events: [TraceEvent], page: TracePageMetadata?) async {
        savedTraces.append(events)
        cachedTrace = ChatSessionCachedTrace(
            eventCount: events.count,
            lastEventId: events.last?.id,
            events: events,
            page: page
        )
    }

    func fetchLatestTrace(
        scope: SessionRouteScope,
        sessionId: String,
        previewBytes: Int
    ) async throws -> ChatSessionTraceSnapshot {
        latestTraceFetches += 1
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
        olderCursors.append(cursor)
        guard let olderTrace else { throw URLError(.unsupportedURL) }
        return try await olderTrace(cursor)
    }

    func fetchCatchUp(
        scope: SessionRouteScope,
        sessionId: String,
        since: Int
    ) async throws -> ChatSessionCatchUpResponse {
        catchUpRequests.append(since)
        guard let catchUp else { throw URLError(.notConnectedToInternet) }
        return try await catchUp(since)
    }
}
