import UIKit

/// The words of a server's tree of places, each said in one place.
enum ServerPlaceWords {
    static var projects: String { String(localized: "Projects") }
    static var archiveSession: String { String(localized: "Archive") }
    static var archive: String { String(localized: "Archived Projects") }
    static var inArchive: String { String(localized: "In the Archive") }
    static var archived: String { String(localized: "This project is in the Archive. Restore it to use it again.") }
    static var projectGone: String { String(localized: "This project was deleted, or you can no longer see it.") }
    static var olderServer: String { String(localized: "This page needs a newer version of Oppi there.") }
    /// A thing whose kind or name may not be said.
    static var thing: String { String(localized: "Item") }
    static var thingNotThere: String { String(localized: "This isn\u{2019}t there, or you can\u{2019}t see it.") }
    static func updateForThing(on server: String) -> String { String(localized: "Update Oppi on \(server) to open this link.") }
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

    /// What leads a project's row whose text is set in `style`: the emoji or picture somebody chose, at the
    /// folder's size, else the symbol they chose or the server gives it, for the row to tint. The folder for
    /// a symbol this system does not have, and while a picture is on its way.
    static func image(
        _ icon: IconChoice?, symbol: String?, assets: IconAssetCache?, style: UIFont.TextStyle = .subheadline
    ) -> UIImage {
        let side = UIFont.scaled(style).lineHeight.rounded(.down)
        if let artwork = EntityIcon.artwork(icon, side: side, assets: assets) { return artwork }
        let name: String? = if case .symbol(let chosen, _)? = icon { chosen } else { symbol }
        return name.flatMap { UIImage(systemName: $0) } ?? .icon(.entityWorkspace)
    }

    /// The quiet mark of a place with something waiting: the session row's attention dot.
    static func waitingMark(palette: ThemePalette) -> UICellAccessory {
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
        dot.backgroundColor = palette.ui.orange
        dot.layer.cornerRadius = 4
        return .customView(configuration: .init(customView: dot, placement: .trailing()))
    }
}
