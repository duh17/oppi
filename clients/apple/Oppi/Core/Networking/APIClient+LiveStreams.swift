import Foundation

extension APIClient {
    /// `GET /media/v1/streams`: the server's live streams and their states, never a key.
    func listLiveStreams() async throws -> LiveStreamList {
        try await get(LiveStreamWire.pathPrefix, as: LiveStreamList.self)
    }

    /// `POST /media/v1/streams/{name}/pause` or `/resume`: stops a stream (its publish ends and
    /// its key is refused until it is resumed) or takes publishes again. Its viewers hear the
    /// change on their sockets.
    func setLiveStreamPaused(name: String, paused: Bool) async throws {
        let encoded = try percentEncodePathSegment(name)
        _ = try await post("\(LiveStreamWire.pathPrefix)/\(encoded)/\(paused ? "pause" : "resume")", body: EmptyBody())
    }
}
