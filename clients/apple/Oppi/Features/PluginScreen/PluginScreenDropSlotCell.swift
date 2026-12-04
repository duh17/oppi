import UIKit

/// Edit's slot in a section with no items, where a dragged one lands: a rounded, dashed outline
/// in the theme's colours with "Drag items here" in it. In a tiles section it is a tile's artwork
/// (`PinTileView.artworkAspect` of the slot's width, its corners), in a rows section a row.
///
/// One accessibility element, its words.
final class PluginScreenDropSlotCell: UICollectionViewListCell {
    private let outline = CAShapeLayer()
    private let label = UILabel()
    private lazy var rowHeight = contentView.heightAnchor.constraint(equalToConstant: 52)
    private var isTile = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        outline.fillColor = nil
        outline.lineWidth = 1.5
        outline.lineDashPattern = [6, 4]
        contentView.layer.addSublayer(outline)
        label.text = String(localized: "Drag items here")
        label.font = UIFont.preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        contentView.addSubview(label)
        rowHeight.priority = .defaultHigh
        // The list paints no card behind it, a press included.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `tile`: a tile's slot in a tiles section; else a row.
    func show(tile: Bool, palette: ThemePalette, identifier: String) {
        isTile = tile
        rowHeight.isActive = !tile
        outline.strokeColor = palette.ui.comment.withAlphaComponent(0.7).cgColor
        label.textColor = palette.ui.comment
        accessibilityLabel = label.text
        accessibilityIdentifier = identifier
        setNeedsLayout()
    }

    /// The outline around the artwork's place, or the row inset from the card's edges.
    private var slot: CGRect {
        let bounds = contentView.bounds
        guard isTile else { return bounds.insetBy(dx: 0, dy: 4) }
        return CGRect(x: 0, y: 0, width: bounds.width, height: (bounds.width * PinTileView.artworkAspect).rounded())
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let slot = slot.insetBy(dx: outline.lineWidth / 2, dy: outline.lineWidth / 2)
        outline.frame = contentView.bounds
        outline.path = UIBezierPath(roundedRect: slot, cornerRadius: isTile ? 14 : 12).cgPath
        label.frame = slot.insetBy(dx: 8, dy: 0)
    }
}
