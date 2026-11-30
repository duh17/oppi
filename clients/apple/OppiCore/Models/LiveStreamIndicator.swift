import Foundation

/// What the server switcher says of one server's live streams, so the owner always knows what the
/// Mac streams: the streams live now, by name, each with who started its publish. Built from the
/// device list (`LiveStreamDirectory`); a paused stream is not live. Generic: it reads names and
/// origins, never a particular stream.
struct LiveStreamIndicator: Equatable, Sendable {
    struct Stream: Equatable, Sendable {
        let name: String
        /// "Started by …"; nil when the server names no one.
        let startedBy: String?
    }

    /// Live streams by name.
    let live: [Stream]

    static let none = Self(streams: [])

    init(streams: some Sequence<LiveStreamSummary>) {
        live = streams
            .filter { $0.live && !$0.paused }
            .sorted { $0.name < $1.name }
            .map { Stream(name: $0.name, startedBy: Self.startedBy($0.publisher ?? $0.origin)) }
    }

    var isLive: Bool { !live.isEmpty }

    /// What the switcher adds to its accessibility value: "Live: browser, sim".
    var accessibilityValue: String? {
        isLive ? String(localized: "Live: \(live.map(\.name).joined(separator: ", "))") : nil
    }

    /// Who `origin` names: the owner as "you", a session by its Agent and name, a plugin by the
    /// session it published from.
    static func startedBy(_ origin: LiveStreamOrigin?) -> String? {
        guard let origin else { return nil }
        let names = [origin.agentName, origin.sessionName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let session = names.isEmpty ? nil : names.joined(separator: " · ")
        switch origin.kind {
        case .owner:
            return String(localized: "Started by you")
        case .session:
            return session.map { String(localized: "Started by \($0)") } ?? String(localized: "Started by a session")
        case .plugin:
            return session.map { String(localized: "Started by a plugin in \($0)") }
                ?? String(localized: "Started by a plugin")
        case .unknown:
            return nil
        }
    }
}
