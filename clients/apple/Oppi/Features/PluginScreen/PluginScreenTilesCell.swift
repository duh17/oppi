import UIKit

/// A plugin page's `tiles` row: its places as the Pinned screen draws pins (`PlaceTilesView`),
/// standing on the page rather than in a row's card, each opening its link as a pin opens, on the
/// page's own server.
@MainActor
final class PluginScreenTilesCell: UICollectionViewListCell {
    private let tiles = PlaceTilesView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        tiles.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tiles)
        // The places stand on the page; the handler keeps the list kit from painting a card.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        // Each tile is its own button; the row is only their container.
        isAccessibilityElement = false
        NSLayoutConstraint.activate([
            tiles.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            tiles.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tiles.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tiles.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Shows `row`'s places on `connection`'s server; each tile is `<identifier>.<tile id>`.
    func configure(_ row: PluginScreenRow, identifier: String, connection: ServerConnection?, palette: ThemePalette) {
        accessibilityIdentifier = identifier
        tiles.apply(
            (row.items ?? []).map { PlaceTile(id: $0.id, link: $0.link, title: $0.title, subtitle: $0.subtitle) },
            serverID: connection?.currentServerId,
            connection: connection,
            palette: palette,
            identifier: { "\(identifier).\($0)" }
        )
    }
}
