import UIKit

/// A full-width segmented control row (the MCP add-server form's transport).
final class AgentNativeEditSegmentedCell: UICollectionViewListCell {
    private let control = UISegmentedControl()
    private var onChange: ((Int) -> Void)?
    /// Inside a row's card: the control between the card's margins.
    private lazy var carded = [
        control.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
        control.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
    ]
    /// Bare: the page's own control, edge to edge with the cards above and below it.
    private lazy var bareEdges = [
        control.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
        control.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onChange?(control.selectedSegmentIndex)
        }, for: .valueChanged)
        contentView.addSubview(control)
        NSLayoutConstraint.activate(carded + [
            control.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            control.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
        ])
        accessibilityElements = [control]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `bare` draws the control with no card behind it, at the full width of the list's cards.
    func configure(titles: [String], selectedIndex: Int, identifier: String, bare: Bool = false, onChange: @escaping (Int) -> Void) {
        self.onChange = onChange
        NSLayoutConstraint.deactivate(bare ? carded : bareEdges)
        NSLayoutConstraint.activate(bare ? bareEdges : carded)
        // A bare control keeps its own clear background; a carded one leaves the list to paint
        // the card (`ListScreenController` sets its handler on a cell without one).
        configurationUpdateHandler = bare ? { cell, _ in cell.backgroundConfiguration = .clear() } : nil
        if (0..<control.numberOfSegments).map({ control.titleForSegment(at: $0) }) != titles {
            control.removeAllSegments()
            for (index, title) in titles.enumerated() {
                control.insertSegment(withTitle: title, at: index, animated: false)
            }
        }
        control.selectedSegmentIndex = selectedIndex
        control.accessibilityIdentifier = identifier
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onChange = nil
    }
}
