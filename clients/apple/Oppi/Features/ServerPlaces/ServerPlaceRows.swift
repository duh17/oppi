import UIKit

/// The words of a server's tree of places, each said in one place.
enum ServerPlaceWords {
    static var projects: String { String(localized: "Projects") }
    static var archiveSession: String { String(localized: "Archive") }
    static var archive: String { String(localized: "Archived Projects") }
    static var inArchive: String { String(localized: "In the Archive") }
    static var archived: String { String(localized: "This project is in the Archive. Restore it on your computer to use it again.") }
    static var projectGone: String { String(localized: "This project was deleted, or you can no longer see it.") }
    static var olderServer: String { String(localized: "This page needs a newer version of Oppi there.") }
    static var thingGone: String { String(localized: "This thing no longer exists.") }

    static func mark(_ mark: SessionMark) -> String {
        switch mark {
        case .needsYou: String(localized: "Needs you")
        case .failed: String(localized: "Failed")
        case .working: String(localized: "Working")
        case .unread: String(localized: "Unread")
        }
    }
}

extension SessionStatusKind {
    /// What a list row says of it; on a server with places its mark, and nothing at rest.
    func word(hasPlaces: Bool) -> String? {
        hasPlaces ? mark.map(ServerPlaceWords.mark) : label
    }
}

/// The rows of a server's tree. A name takes two lines, and as many as it needs at the accessibility text
/// sizes (`large`).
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
}
