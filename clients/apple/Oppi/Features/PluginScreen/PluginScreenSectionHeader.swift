import UIKit

/// The heading of a plugin page's collection section (`layout`): the fold's chevron leading, the
/// section's name, its item count while folded, and its menu's … at the trailing edge. A tap on
/// the heading folds or unfolds it; a secondary click (a long press on a touch screen) opens the
/// same menu as the …. The holding surface's controls (a chat drawer's open button), when this is
/// the page's first header line, end the line after the ….
///
/// In Edit the … and the secondary click are off, and the heading of the section a drag would
/// drop its item in is lit.
///
/// The heading is one button for the fold (`<identifier>`); the … is its own (`<identifier>.menu`).
final class PluginScreenSectionHeader: UICollectionReusableView, UIContextMenuInteractionDelegate {
    static let kind = "pluginScreen.sectionHeader"

    struct Content {
        var title: String?
        /// Nil: the section does not fold.
        var folded: Bool?
        var count: Int
        /// Read as the menu opens, so its checkmarks are current.
        var menu: (() -> [UIMenuElement])?
        var menuEnabled = true
        var isDropTarget = false
        var identifier: String
        var palette: ThemePalette
    }

    private let highlight = UIView()
    private let chevron = UIImageView()
    private let titleLabel = UILabel()
    private let countLabel = PaddedLabel()
    private let menuButton = UIButton(configuration: .plain())
    private let trailing = UIStackView()
    private let row = UIStackView()
    private var content: Content?
    private var onToggle: (() -> Void)?
    private lazy var contextMenu = UIContextMenuInteraction(delegate: self)

    override init(frame: CGRect) {
        super.init(frame: frame)
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        chevron.contentMode = .center
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.widthAnchor.constraint(equalToConstant: 18).isActive = true
        titleLabel.font = UIFont.preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        countLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        countLabel.adjustsFontForContentSizeCategory = true
        countLabel.layer.cornerRadius = 9
        countLabel.layer.cornerCurve = .continuous
        countLabel.clipsToBounds = true
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        // A plain glyph, quieter than the heading it ends: the system's own … for more.
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "ellipsis.circle")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 4)
        // The glyph says it opens a menu; no pull-down chevron beside it (a Mac adds one).
        configuration.indicator = .none
        menuButton.configuration = configuration
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.accessibilityLabel = String(localized: "More")
        menuButton.setContentHuggingPriority(.required, for: .horizontal)
        trailing.axis = .horizontal
        trailing.alignment = .center
        trailing.spacing = 10
        trailing.addArrangedSubview(menuButton)
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        for view in [chevron, titleLabel, countLabel, spacer, trailing] as [UIView] { row.addArrangedSubview(view) }
        row.setCustomSpacing(8, after: titleLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        highlight.translatesAutoresizingMaskIntoConstraints = false
        highlight.layer.cornerRadius = 10
        highlight.layer.cornerCurve = .continuous
        highlight.isUserInteractionEnabled = false
        addSubview(highlight)
        addSubview(row)
        NSLayoutConstraint.activate([
            highlight.topAnchor.constraint(equalTo: row.topAnchor, constant: -4),
            highlight.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: 4),
            highlight.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: -8),
            highlight.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: 4),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggle)))
        addInteraction(contextMenu)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Shows `content`; `toggle` folds or unfolds the section. `controls`, the holding surface's,
    /// end the line when this is its first header.
    func configure(_ content: Content, controls: UIView?, toggle: @escaping () -> Void) {
        self.content = content
        onToggle = toggle
        let ui = content.palette.ui
        chevron.isHidden = content.folded == nil
        chevron.image = UIImage(systemName: content.folded == true ? "chevron.right" : "chevron.down")
        chevron.tintColor = ui.comment
        titleLabel.text = content.title
        titleLabel.textColor = content.isDropTarget ? ui.blue : ui.fg
        highlight.backgroundColor = ui.blue.withAlphaComponent(0.14)
        highlight.isHidden = !content.isDropTarget
        titleLabel.isHidden = content.title == nil
        countLabel.text = "\(content.count)"
        countLabel.textColor = ui.comment
        countLabel.backgroundColor = ui.bgHighlight
        countLabel.isHidden = content.folded != true
        menuButton.isHidden = content.menu == nil
        menuButton.isEnabled = content.menuEnabled
        menuButton.tintColor = ui.comment
        menuButton.accessibilityIdentifier = "\(content.identifier).menu"
        menuButton.menu = content.menu.map { make in
            UIMenu(children: [UIDeferredMenuElement.uncached { completion in
                MainActor.assumeIsolated { completion(make()) }
            }])
        }
        for view in trailing.arrangedSubviews where view !== menuButton { view.removeFromSuperview() }
        if let controls { trailing.addArrangedSubview(controls) }
        // The heading is the fold's button; its … and the surface's controls are their own.
        var elements: [Any] = [FoldElement(header: self)]
        if !menuButton.isHidden { elements.append(menuButton) }
        if let controls { elements.append(controls) }
        accessibilityElements = elements
    }

    @objc private func toggle() {
        guard content?.folded != nil else { return }
        onToggle?()
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let make = content?.menu, content?.menuEnabled == true else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: make()) })
    }

    /// The heading as one element: its title and count, a button that folds it.
    private final class FoldElement: UIAccessibilityElement {
        private weak var header: PluginScreenSectionHeader?

        init(header: PluginScreenSectionHeader) {
            self.header = header
            super.init(accessibilityContainer: header)
            let content = header.content
            accessibilityIdentifier = content?.identifier
            accessibilityLabel = content?.title
            accessibilityTraits = content?.folded == nil ? .header : [.header, .button]
            accessibilityValue = content?.folded.map { folded in
                folded
                    ? String(localized: "Collapsed, \(content?.count ?? 0) items")
                    : String(localized: "Expanded")
            }
        }

        override var accessibilityFrameInContainerSpace: CGRect {
            get { header?.bounds ?? .zero }
            set { super.accessibilityFrameInContainerSpace = newValue }
        }

        override func accessibilityActivate() -> Bool {
            guard let header, header.content?.folded != nil else { return false }
            header.onToggle?()
            return true
        }
    }
}

/// A label with room around its text: the folded count's pill.
private final class PaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 1, left: 7, bottom: 1, right: 7)

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
}
