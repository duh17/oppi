import Foundation
import Observation

/// One chat's index of views (`ChatViews`), watched on its server's `PluginScreenStream` while the
/// chat shows: the pills its strip draws (`pills`). The stream's own rules hold: in the background
/// its socket closes and the watch is kept, and the foreground sends it again for the index's
/// current value.
///
/// The chat asks for the watch only while it shows a durable session on a server that draws this
/// app's plugin pages (`ChatViewController.followChatViews`): a Classic chat has none. An `ended`
/// (a server from before chat views ends it `gone`) means no views, with nothing to say, and the
/// index is not asked again until the chat shows again.
@MainActor @Observable
final class ChatViewIndex {
    private(set) var pills: [ChatViewPill] = []

    @ObservationIgnored private var stream: PluginScreenStream?
    @ObservationIgnored private var watchId: String?
    @ObservationIgnored private var replica = PluginScreenReplica()
    @ObservationIgnored private var sessionId: String?
    /// The watch ended: not asked again while the chat shows.
    @ObservationIgnored private var ended = false

    /// Watches chat `sessionId`'s index on `connection`'s server while `shows`; stops otherwise.
    func follow(_ connection: ServerConnection, sessionId: String, shows: Bool) {
        guard shows else { return stop() }
        guard watchId == nil, !ended else { return }
        if stream == nil { stream = PluginScreenStream.shared(for: connection) }
        guard let stream else { return }
        self.sessionId = sessionId
        replica = PluginScreenReplica()
        watchId = stream.watch(
            entry: ChatViews.indexEntry, scope: ChatViews.scope(sessionId: sessionId), page: ChatViews.indexPage
        ) { [weak self] message in self?.receive(message) }
    }

    /// The chat left the screen: the watch goes and the pills stay until it shows again, which
    /// watches again for the current ones. The index may be asked again then.
    func stop() {
        if let watchId { stream?.unwatch(watchId) }
        watchId = nil
        ended = false
    }

    func receive(_ message: PluginScreenServerMessage) {
        switch message {
        case .value, .ops:
            do {
                guard let page = try replica.apply(message), let sessionId else { return }
                let next = ChatViews.pills(in: page, sessionId: sessionId)
                if next != pills { pills = next }
            } catch {
                // An unfaithful copy: watch again for a fresh value.
                guard let stream, let sessionId, let watchId else { return }
                stream.unwatch(watchId)
                self.watchId = nil
                replica = PluginScreenReplica()
                self.watchId = stream.watch(
                    entry: ChatViews.indexEntry, scope: ChatViews.scope(sessionId: sessionId), page: ChatViews.indexPage
                ) { [weak self] message in self?.receive(message) }
            }
        case .ended:
            watchId = nil
            ended = true
            if !pills.isEmpty { pills = [] }
        case .failed, .result, .authRenewResult, .unknown:
            // A refused value keeps the last pills, as a page keeps its last rows.
            break
        }
    }
}
