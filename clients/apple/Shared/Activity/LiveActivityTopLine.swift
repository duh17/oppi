import Foundation

/// The Live Activity's top line: what has waited longest on the person, opened for display
/// (protocol/push/spec.md "Live Activity"). A pushed card carries it sealed
/// (`ContentState.top`), which only this phone's push key opens; a card the app drives carries
/// it in the clear (`ContentState.waiting`). App Lock and scoped locks hide the session's name
/// and what it asks, as they do for alerts (spec §2.6); the line then says only what kind of
/// wait it is. Tapping the card opens that session either way: the app asks to unlock first.
struct LiveActivityTopLine: Equatable {
    /// The session's name and what it waits on; nil when a lock hides them or they are unknown.
    let name: String?
    let message: String?
    /// What kind of wait it is, in the fixed words of a redacted alert ("Waiting for your answer.").
    let fixed: String
    /// Opens the waiting session on its server.
    let url: URL?

    /// Nil when nothing needs you, or a sealed line does not open on this phone (no push key, or
    /// not a Needs you from a paired server): the card shows the counts alone.
    static func resolve(
        _ state: OppiActivityAttributes.ContentState,
        key: (Data) -> PushKeyMaterial?,
        redaction: () -> PushRedactionSnapshot
    ) -> Self? {
        guard state.needsYou > 0, let waiting = waiting(state, key: key) else { return nil }
        let kind = waiting.kind.flatMap(PushPlaintext.Kind.init(rawValue:))
        let redacted = redaction().redacts(
            serverId: waiting.serverId,
            workspaceId: waiting.workspaceId,
            sessionId: waiting.sessionId,
            parentSessionIds: waiting.parentSessionIds ?? []
        )
        return Self(
            name: redacted ? nil : waiting.name.flatMap(nonEmpty),
            message: redacted ? nil : waiting.message.flatMap(nonEmpty),
            fixed: PushAlertPresentation.fixedText(event: .blocked, kind: kind).body,
            url: sessionURL(serverId: waiting.serverId, sessionId: waiting.sessionId)
        )
    }

    private static func waiting(
        _ state: OppiActivityAttributes.ContentState,
        key: (Data) -> PushKeyMaterial?
    ) -> OppiActivityAttributes.Waiting? {
        if let waiting = state.waiting { return waiting }
        // No freshness check: the line shows for as long as the card says something waits.
        guard let sealed = state.top,
              let opened = try? PushEnvelopeOpener.openSigned(base64url: sealed, key: key),
              opened.plaintext.event == .blocked,
              let sessionId = opened.plaintext.sessionId else { return nil }
        return OppiActivityAttributes.Waiting(
            serverId: opened.serverId,
            workspaceId: opened.plaintext.workspaceId,
            sessionId: sessionId,
            name: opened.plaintext.subtitle,
            message: opened.plaintext.body,
            kind: opened.plaintext.kind?.rawValue,
            parentSessionIds: opened.plaintext.parentSessionIds
        )
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `oppi://session/<id>?server=<id>` (protocol/links.json).
    static func sessionURL(serverId: String, sessionId: String) -> URL? {
        var components = URLComponents()
        components.scheme = "oppi"
        components.host = "session"
        components.path = "/" + sessionId
        components.queryItems = [URLQueryItem(name: "server", value: serverId)]
        return components.url
    }

    /// The session list, when nothing waits. The card does not name its server, so this opens
    /// the list of the server the app shows.
    static let sessionsURL = URL(string: "oppi://sessions")
}
