import UIKit

/// A `tiles` node: the shared place tiles (`PlaceTilesView`), each opening its `oppi://` pane
/// link: in a panel pane on that pane's own stack, elsewhere as a pin opens. Identifiers come from
/// the surface's own ids; nothing here reads which extension sent it.
@MainActor
final class BlocksTilesView: UIView, BlocksColumnFillable {
    private let tiles = PlaceTilesView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        tiles.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tiles)
        NSLayoutConstraint.activate([
            tiles.topAnchor.constraint(equalTo: topAnchor),
            tiles.bottomAnchor.constraint(equalTo: bottomAnchor),
            tiles.leadingAnchor.constraint(equalTo: leadingAnchor),
            tiles.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        tiles.opensInPlace = { [weak self] route in self?.openInPanel(route) ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(
        tiles content: ExtensionUISurfaceTilesNode,
        node: ExtensionUISurfaceNode,
        environment: ExtensionSurfaceBlocksEnvironment
    ) {
        accessibilityIdentifier = environment.identifier(for: node)
        let root = environment.identifierRoot
        let server = environment.context.server
        serverID = server?.id
        tiles.apply(
            content.items.map { PlaceTile(id: $0.id, link: $0.link, title: $0.title, subtitle: $0.subtitle) },
            serverID: server?.id,
            connection: server?.connection,
            palette: environment.palette,
            identifier: { ExtensionSurfaceIdentity.element(root: root, key: $0) }
        )
    }

    /// In a panel pane a place opens on that pane's own stack, with Back to the panel
    /// (`ExtensionPanelViewController.openPlace`); anywhere else (a chat's drawer, its full-screen
    /// reader) it opens as a pin opens.
    private func openInPanel(_ route: PaneRoute) -> Bool {
        guard let serverID, let panel = sequence(first: self as UIResponder, next: \.next).lazy
            .compactMap({ $0 as? ExtensionPanelViewController }).first else { return false }
        panel.openPlace(PaneStackEntry(serverId: serverID, route: route))
        return true
    }

    private var serverID: String?
}
