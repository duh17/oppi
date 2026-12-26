import Foundation

/// A place a tile previews: an `oppi://` pane link, and the words that go over the place's own.
/// A plugin page's tiles section holds these (`PluginScreenViewController+Collections`), drawn as
/// the Pinned screen draws pins (`PinTileView`). Everything a tile shows comes from its link and
/// the words it carries; nothing here reads who sent it.
struct PlaceTile: Equatable {
    let id: String
    let link: String
    var title: String?
    var subtitle: String?
    /// `title` stands in for the place's own name: a web page's own title replaces it.
    var titleFromLink = false
    /// Its sender says the place is not there any more; `subtitle` says why.
    var isGone = false

    private var decoded: PaneLink? {
        guard let url = URL(string: link), case .success(let link)? = PaneLinkCodec.decode(url) else { return nil }
        return link
    }

    /// The route the link names; nil for a newer server's route this build does not open.
    var route: PaneRoute? { decoded?.route }

    /// The link leads to one message of a chat (`at=`), so the tile is about what stands there, not about the chat.
    var isMessage: Bool { decoded?.at != nil }

    /// The tile as the Pinned screen would show a pin of the same place: the tile's words over the
    /// place's own, why it cannot open over both.
    @MainActor
    func place(route: PaneRoute, preview: PinPreview?, serverID: String?, connection: ServerConnection?) -> PinTilePlace {
        let names = connection.map { PinsSection.names(for: route, connection: $0) } ?? .none
        let isLocked = serverID.map {
            ScopedLockService.shared.isLocked(PaneEntries.lockTarget(PaneStackEntry(serverId: $0, route: route)))
        } ?? false
        // The lock hides what a thing is, also in its sender's words.
        let isHidden = if isLocked, case .thing = route { true } else { false }
        let (title, subtitle) = isHidden ? (nil, nil) : (title, subtitle)
        let isGone = isGone || preview?.isMissing == true
        let detail: String? = if self.isGone {
            subtitle ?? PaneRoute.notFound
        } else if isGone {
            PaneRoute.notFound
        } else {
            subtitle ?? route.placeLocation(names)
        }
        return PinTilePlace(
            route: route,
            title: title ?? route.placeName(names),
            detail: detail,
            keepsTitle: title != nil && !titleFromLink,
            keepsDetail: subtitle != nil,
            isGone: isGone,
            isLocked: isLocked
        )
    }
}
