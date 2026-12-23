import UIKit

/// The words of a server's tree of places, each said in one place.
enum ServerPlaceWords {
    /// The wire's items: the person reads the word the server's own screen has for them.
    static var things: String { String(localized: "Things") }
    static var sessions: String { String(localized: "Sessions") }
    static var loadMore: String { String(localized: "Load more") }
    static var olderSessions: String { String(localized: "Older sessions are in Pi Roam on your computer.") }
    static var projects: String { String(localized: "Projects") }
    static var archive: String { String(localized: "Archived Projects") }
    static var startHere: String { String(localized: "Start one below.") }
    static var startHereWithThings: String { String(localized: "Start one below. It can use the things here.") }
    static var inArchive: String { String(localized: "In the Archive") }
    static var archived: String { String(localized: "This project is in the Archive. Restore it on your computer to use it again.") }
    static var projectGone: String { String(localized: "This project was deleted, or you can no longer see it.") }
    static var thingGone: String { String(localized: "This thing no longer exists.") }

    static func all(_ count: Int) -> String { String(localized: "All \(count)") }

    static func mark(_ mark: SessionMark) -> String {
        switch mark {
        case .needsYou: String(localized: "Needs you")
        case .failed: String(localized: "Failed")
        case .working: String(localized: "Working")
        case .unread: String(localized: "Unread")
        }
    }
}

/// The rows of a server's tree and of a place's page. A name takes two lines, and as many as it needs at
/// the accessibility text sizes (`large`), where what stands beside it goes under it.
@MainActor
enum ServerPlaceRows {
    /// A symbol in a column of its own, and a name.
    static func named(
        _ title: String, image: UIImage, tint: UIColor, column: CGFloat, large: Bool, palette: ThemePalette
    ) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.cell()
        content.axesPreservingSuperviewLayoutMargins = .horizontal
        content.image = image
        content.imageProperties.tintColor = tint
        content.imageProperties.preferredSymbolConfiguration = .init(textStyle: .subheadline)
        content.imageProperties.reservedLayoutSize = CGSize(width: column, height: 0)
        content.imageProperties.maximumSize = CGSize(width: column - 2, height: column - 2)
        content.imageToTextPadding = SessionRowIdentity.spacing
        content.text = title
        content.textProperties.font = .scaled(.subheadline)
        content.textProperties.color = palette.ui.fg
        content.textProperties.numberOfLines = large ? 0 : 2
        content.secondaryTextProperties.font = .scaled(.caption1)
        content.secondaryTextProperties.color = palette.ui.comment
        content.textToSecondaryTextVerticalPadding = 2
        return content
    }

    /// The server's symbol when this system has it.
    static func image(_ symbol: String?, or fallback: IconRole) -> UIImage {
        symbol.flatMap { UIImage(systemName: $0) } ?? .icon(fallback)
    }

    /// The quiet mark of a place with something waiting: the session row's attention dot.
    static func waitingMark(palette: ThemePalette) -> UICellAccessory {
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
        dot.backgroundColor = palette.ui.orange
        dot.layer.cornerRadius = 4
        return .customView(configuration: .init(customView: dot, placement: .trailing()))
    }

    /// A session: its icon, its name, when it last did something, its mark, and why it failed.
    static func session(_ row: Session, large: Bool, palette: ThemePalette) -> UIView {
        let icon = SessionGridBadgeView(iconSize: SessionRowIdentity.current.side, shape: .circle)
        icon.configure(sessionId: row.id, agentId: nil, agentIcon: nil, iconAssetCache: nil)
        icon.widthAnchor.constraint(equalToConstant: SessionRowIdentity.current.columnWidth).isActive = true
        let lock = UILabel()
        SessionRowText.setLockBadge(row.lock, on: lock, color: palette.ui.comment, key: row.id)
        // One line each: a stack shares its width among every label that may wrap.
        var end = [ControlRowViews.label(row.time, style: .caption1, color: palette.ui.comment, lines: 1)]
        if let mark = row.mark {
            let color = switch mark {
            case .needsYou: palette.ui.orange
            case .failed: palette.ui.red
            case .working: palette.ui.blue
            case .unread: palette.ui.green
            }
            end.append(ControlRowViews.label(ServerPlaceWords.mark(mark), style: .caption1, weight: .semibold, color: color, lines: 1))
        }
        for label in end + [lock] { label.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let side = ControlRowViews.stack(end, axis: large ? .horizontal : .vertical, spacing: large ? 8 : 4, alignment: large ? .center : .trailing)
        side.setContentHuggingPriority(.required, for: .horizontal)
        var names = [ControlRowViews.label(row.title, style: .body, color: palette.ui.fg, lines: large ? 0 : 2)]
        if let reason = row.reason { names.append(ControlRowViews.label(reason, style: .caption1, color: palette.ui.comment, lines: large ? 0 : 2)) }
        // They take the width the others leave, and wrap in it.
        for label in names { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = ControlRowViews.stack(names + (large ? [side] : []), spacing: 2, alignment: .leading)
        let views = [icon, text, lock, SessionRowSpacer(minWidth: 0)] + (large ? [] : [side])
        let line = ControlRowViews.stack(views, axis: .horizontal, spacing: SessionRowIdentity.spacing, alignment: .center)
        line.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        line.isAccessibilityElement = true
        line.accessibilityTraits = .button
        line.accessibilityIdentifier = "session.nav.\(row.id)"
        line.accessibilityLabel = [row.title, row.mark.map(ServerPlaceWords.mark), row.reason, row.time].compactMap { $0 }.joined(separator: ", ")
        return line
    }

    /// What a session's row draws.
    struct Session: Equatable {
        let id: String
        let title: String
        let time: String
        let mark: SessionMark?
        let reason: String?
        let lock: ScopedLockState
    }
}
