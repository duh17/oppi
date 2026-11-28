import Foundation

/// A live view in a chat's timeline: the stream a tool row of the running turn names in its
/// `details.liveStream`, shown once, after the newest row that names it, so it follows the work
/// down the chat as the turn goes on. It shows only while the session is busy: the tool that
/// streams stops when its turn ends, and an old turn's streams have nothing to show.
///
/// Any tool may name a stream: an extension that streams its work (a browser it drives, a
/// simulator) gets the same view, read from the tool's result, never from its name.
struct TimelineLiveStreamTail: Equatable {
    let stream: ToolLiveStream
    /// The server of the session the rows came from: the stream is that server's.
    let serverID: String?

    /// The views a session shows now, keyed by the item id of the tool row each follows: while
    /// it is busy, for each stream a tool row of the current turn (the items after the last user
    /// message) names, the newest of those rows.
    static func tails(
        items: [ChatItem],
        isBusy: Bool,
        serverID: String?,
        details: (String) -> JSONValue?
    ) -> [String: Self] {
        guard isBusy else { return [:] }
        var tails: [String: Self] = [:]
        var named: Set<String> = []
        for item in items.reversed() {
            if case .userMessage = item { break }
            guard case .toolCall(let id, _, _, _, _, _, _) = item,
                  let stream = ToolLiveStream.from(details: details(id)),
                  named.insert(stream.name).inserted else { continue }
            tails[id] = Self(stream: stream, serverID: serverID)
        }
        return tails
    }
}
