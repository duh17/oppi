import Foundation

// Chat views: plugin views about one chat, each listed by its composer as a pill. A durable chat's
// index is one plugin page (`oppi.chat` in `session:<id>`, `protocol/screens.json` `chatIndex`): an
// `item` per view live in that chat, made from the view's `summary`, whose `link` opens the view.
// The app reads only that page and the link, never a view's id, so every chat view takes one path.

enum ChatViews {
    /// The index's entry and page, watched on `WS /screens/stream` in the chat's scope.
    static let indexEntry = "oppi.chat"
    static let indexPage = "list"
    /// What a chat's own screen says it draws of the index. A list of chats watches it for tallies alone.
    static let draws = ["pills"]

    /// The screens scope of one chat: its index and each of its views are watched in it.
    static func scope(sessionId: String) -> String { "session:\(sessionId)" }

    /// One pill per item of `page` that draws as itself and links a view of chat `sessionId`
    /// (`oppi://panel?session=<id>&id=<view>`), in the index's order. Any other row is not a view
    /// this chat can open, so it has no pill.
    static func pills(in page: PluginScreenPage, sessionId: String) -> [ChatViewPill] {
        page.sections.flatMap(\.rows).compactMap { row in
            guard row.kind == "item", row.drawsAsItself, let title = row.title,
                  let text = row.link, let url = URL(string: text),
                  case .success(let link)? = PaneLinkCodec.decode(url), link.server == nil,
                  case .panel(let session?, let id, .none, let page) = link.route, session == sessionId else { return nil }
            return ChatViewPill(
                id: id, page: page, title: title, symbol: row.symbol, status: row.status,
                since: row.since, progress: row.progress, tallies: row.tallies
            )
        }
    }
}

/// One chat view's pill, from its index item: the view's summary.
struct ChatViewPill: Equatable, Hashable, Sendable {
    /// The view's id, as its link names it.
    let id: String
    /// The page the link opens; nil is the view's first.
    var page: String?
    let title: String
    /// An SF Symbol from the server's allow-list.
    var symbol: String?
    /// The status word and its tone (`secondary`, `accent`, `success`, `warning`, `danger`).
    var status: PluginScreenRow.Status?
    /// Running work's start, epoch milliseconds: the pill counts up from it while it shows.
    var since: Double?
    /// Running work's progress, 0 to 1, shown as a percentage.
    var progress: Double?
    /// Counts by state from the view's summary; zero values are never shown.
    var tallies: [PluginScreenTally]?

    /// Non-zero tallies in the server's order.
    var visibleTallies: [PluginScreenTally] {
        (tallies ?? []).filter { $0.value > 0 }
    }

    /// The view's route beside chat `sessionId` (`oppi://panel`): its pane, its pin.
    func route(sessionId: String) -> PaneRoute {
        .panel(session: sessionId, id: id, page: page)
    }

    /// Elapsed time and progress after tallies or status, joined by a middle dot.
    func trailingDetail(at now: Date) -> String? {
        var parts: [String] = []
        if let since { parts.append(ElapsedCount.text(since: ElapsedCount.start(epochMilliseconds: since), at: now)) }
        if let progress, progress.isFinite {
            parts.append("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    /// The pill's words after its title, at `now`: tallies (or the status word), the running count,
    /// and the progress, as text. Nothing on a pill moves but this count.
    func detail(at now: Date) -> String? {
        var parts: [String] = []
        let shown = visibleTallies
        if !shown.isEmpty {
            parts.append(contentsOf: shown.map { "\($0.value) \($0.title)" })
        } else if let text = status?.text.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            parts.append(text)
        }
        if let trailing = trailingDetail(at: now) { parts.append(trailing) }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }
}

/// The size a chat view opens at (`/server/info` `chat` `size`): the drawer's height and the pane's
/// first width. A size this app does not know is `regular`.
enum ChatViewSize: String, Sendable {
    case narrow, regular, wide

    init(_ raw: String?) {
        self = raw.flatMap(Self.init(rawValue:)) ?? .regular
    }
}

/// What stands beside the rows of views in the sidebar: an index of its own, watched while the sidebar shows.
enum SidebarLive {
    static let entry = "oppi.sidebar"
    static let page = "list"

    /// A number at the end of a row, or a few words under its title, and all of it as VoiceOver says it.
    struct Mark: Equatable, Sendable {
        let text: String
        let isNumber: Bool
        let spoken: String
        var tone: String?
    }

    /// The marks of `page`, by the views' ids; a view with nothing to say has none.
    static func marks(in page: PluginScreenPage) -> [String: Mark] {
        let marks = page.sections.flatMap(\.rows).compactMap { row -> (String, Mark)? in
            if let tally = row.tallies?.first(where: { $0.value > 0 }) {
                return (row.id, Mark(text: "\(tally.value)", isNumber: true, spoken: "\(tally.value) \(tally.title)", tone: tally.tone))
            }
            guard let status = row.status, !status.text.isEmpty else { return nil }
            return (row.id, Mark(text: status.text, isNumber: Int(status.text) != nil, spoken: status.text, tone: status.tone))
        }
        return Dictionary(marks, uniquingKeysWith: { first, _ in first })
    }
}
