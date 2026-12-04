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

    /// The route the link names; nil for a newer server's route this build does not open.
    var route: PaneRoute? {
        guard let url = URL(string: link), case .success(let link)? = PaneLinkCodec.decode(url) else { return nil }
        return link.route
    }

    /// The tile as the Pinned screen would show a pin of the same place: the tile's words over the
    /// place's own, why it cannot open over both.
    @MainActor
    func place(route: PaneRoute, preview: PinPreview?, serverID: String?, connection: ServerConnection?) -> PinTilePlace {
        let names = connection.map { PinsSection.names(for: route, connection: $0) } ?? .none
        let isGone = preview?.isMissing == true
        let detail: String? = isGone ? PaneRoute.notFound : subtitle ?? route.placeLocation(names)
        var isLocked = false
        if let serverID, let workspaceId = route.workspaceId {
            isLocked = ScopedLockService.shared.isLocked(.workspace(serverId: serverID, workspaceId: workspaceId))
        }
        return PinTilePlace(
            route: route,
            title: title ?? route.placeName(names),
            detail: detail,
            keepsTitle: title != nil,
            keepsDetail: subtitle != nil,
            isGone: isGone,
            isLocked: isLocked
        )
    }
}
