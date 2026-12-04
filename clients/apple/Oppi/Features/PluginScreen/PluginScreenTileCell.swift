import UIKit

/// An item of a plugin page's tiles section, drawn as the Pinned screen draws a pin
/// (`PinTileView`). In Edit a handle on its artwork's corner says it moves, as a row's reorder
/// control does; a long press (a click and drag on a Mac) moves it.
///
/// The cell is its own accessibility element, a button named by the tile's words.
final class PluginScreenTileCell: UICollectionViewCell {
    private let tile = PinTileView()
    private let handle = UIImageView(image: UIImage(systemName: "line.3.horizontal"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        handle.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        handle.contentMode = .center
        handle.layer.cornerRadius = 13
        handle.layer.cornerCurve = .continuous
        handle.clipsToBounds = true
        for view in [tile, handle] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            tile.topAnchor.constraint(equalTo: contentView.topAnchor),
            tile.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tile.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tile.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            handle.topAnchor.constraint(equalTo: tile.artworkView.topAnchor, constant: 6),
            handle.trailingAnchor.constraint(equalTo: tile.artworkView.trailingAnchor, constant: -6),
            handle.widthAnchor.constraint(equalToConstant: 26),
            handle.heightAnchor.constraint(equalToConstant: 26),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        PluginScreenViewController.lift(self, false)
    }

    /// Shows `content`; `moves` shows Edit's handle.
    func show(_ content: PinTileView.Content, moves: Bool, palette: ThemePalette, identifier: String) {
        tile.show(content, palette: palette)
        handle.isHidden = !moves
        handle.tintColor = palette.ui.fg
        handle.backgroundColor = palette.ui.bg.withAlphaComponent(0.85)
        accessibilityIdentifier = identifier
        accessibilityLabel = content.accessibilityLabel
    }

    override var isHighlighted: Bool {
        didSet { tile.isPressed = isHighlighted }
    }
}
