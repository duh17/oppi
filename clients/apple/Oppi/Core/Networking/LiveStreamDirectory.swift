import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LiveStream")

/// One server's live streams as a device lists them (`GET /media/v1/streams` plus
/// `live_streams_changed`), for what shows a stream's state without watching it: a pinned
/// stream's row. Each `ServerConnection` owns one. Nothing reads the list until something asks
/// for a stream's state; after that, every change the server announces reads it again.
@MainActor @Observable
final class LiveStreamDirectory {
    /// The streams by name as last read; nil before the first read answers.
    private(set) var streams: [String: LiveStreamSummary]?
    /// The last read was refused: Live Streams is off on the server.
    private(set) var isOff = false
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var firstReadRequested = false

    /// Stream `name` as last read; nil before a read, or when the server has no such stream.
    /// The first ask starts the first read through `api`.
    func summary(named name: String, api: APIClient?) -> LiveStreamSummary? {
        if streams == nil, !firstReadRequested, let api {
            firstReadRequested = true
            Task { await refresh(api: api) }
        }
        return streams?[name]
    }

    /// Reads the list. An answer older than another read started since is dropped.
    func refresh(api: APIClient) async {
        sequence &+= 1
        let current = sequence
        do {
            let list = try await api.listLiveStreams()
            guard current == sequence else { return }
            let next = Dictionary(list.streams.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            if streams != next { streams = next }
            if isOff { isOff = false }
        } catch APIError.server(404, _), APIError.codedServer(404, _, _) {
            // A device's list answers 404 while the switch is off.
            guard current == sequence else { return }
            if streams?.isEmpty != true { streams = [:] }
            if !isOff { isOff = true }
        } catch {
            logger.error("Failed to read live streams: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A change the server announced, a reconnect, or a screen coming back: read again if
    /// anything has asked before.
    func noteChanged(api: APIClient?) {
        guard let api, firstReadRequested else { return }
        Task { await refresh(api: api) }
    }
}
