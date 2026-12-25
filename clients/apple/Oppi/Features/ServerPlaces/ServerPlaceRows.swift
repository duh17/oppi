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

    /// Under the name of a project deep in the tree.
    static func inside(_ parent: String) -> String { String(localized: "in \(parent)") }
    static var holdsOpenProject: String { String(localized: "The open project is inside") }
    static func level(_ level: Int) -> String { String(localized: "Level \(level)") }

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

/// What rows that name a project draw beside its name.
@MainActor
enum ServerPlaceRows {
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
