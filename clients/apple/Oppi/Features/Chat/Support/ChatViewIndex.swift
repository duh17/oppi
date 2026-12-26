import Foundation

/// One chat's index of views (`ChatViews`), watched on its server while the chat shows: the pills its
/// strip draws (`pills`).
///
/// The chat asks for the watch only while it shows a durable session on a server that draws this
/// app's plugin pages (`ChatViewController.followChatViews`): a Classic chat has none. A server from
/// before chat views ends it `gone`: no views, with nothing to say.
@MainActor @Observable
final class ChatViewIndex {
    private var index: ScreenWatch<PluginScreenPage>?
    private var sessionId = ""

    var pills: [ChatViewPill] { index?.value.map { ChatViews.pills(in: $0, sessionId: sessionId) } ?? [] }

    /// Watches chat `sessionId`'s index on `connection`'s server while `shows`; stops otherwise.
    func follow(_ connection: ServerConnection, sessionId: String, shows: Bool) {
        guard shows else { return stop() }
        if index == nil {
            self.sessionId = sessionId
            index = ScreenWatch(
                entry: ChatViews.indexEntry, scope: ChatViews.scope(sessionId: sessionId), page: ChatViews.indexPage,
                draws: { _ in ChatViews.draws }, connection: connection
            )
        }
        index?.resume()
    }

    /// The chat left the screen: the watch goes and the pills stay until it shows again, which
    /// watches again for the current ones. An index that ended may be asked for again then.
    func stop() {
        index?.pause()
        if index?.end != nil { index = nil }
    }
}
