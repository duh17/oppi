import UIKit

/// The row that floats over the end of a page about one thing: its buttons, each a piece of glass in one
/// container, so that they are drawn together and never sample each other. The list fades softly
/// under it and scrolls clear of it.
final class PageFootView: UIVisualEffectView {
    static let margin: CGFloat = 16

    private weak var list: UIScrollView?
    private(set) var row: UIStackView?
    private var rests: NSLayoutConstraint?
    private weak var restsOn: UIView?

    init() {
        let container = UIGlassContainerEffect()
        container.spacing = 4
        super.init(effect: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Puts the row over the end of `list`, above the keyboard while it is up.
    func install(in view: UIView, over list: UIScrollView) {
        self.list = list
        translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(self)
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = list
        edge.edge = .bottom
        addInteraction(edge)
        list.bottomEdgeEffect.style = .soft
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: list.safeAreaLayoutGuide.leadingAnchor, constant: Self.margin),
            trailingAnchor.constraint(equalTo: list.safeAreaLayoutGuide.trailingAnchor, constant: -Self.margin),
            bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -4),
        ])
        rest(on: nil)
    }

    /// Stands on `other`, which floats at the page's end already; nil stands on the safe area. Cheap to call
    /// on every layout pass: it is compared by the view, as UIKit may make an anchor anew each time.
    func rest(on other: UIView?) {
        guard let superview, rests == nil || other !== restsOn else { return }
        restsOn = other
        rests?.isActive = false
        let edge = other?.topAnchor ?? superview.safeAreaLayoutGuide.bottomAnchor
        let next = bottomAnchor.constraint(equalTo: edge, constant: -4)
        next.priority = .defaultHigh
        next.isActive = true
        rests = next
    }

    /// Shows `row`, made for `PageButtonStyle.Ground.floating`; nil hides the foot.
    func show(_ row: UIStackView?) {
        self.row?.removeFromSuperview()
        self.row = row
        isHidden = row == nil
        guard let row else { return }
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    /// Room under the list's end for the row, from the page's `viewDidLayoutSubviews()`.
    func insetContent() {
        guard let list, let superview else { return }
        let covered = isHidden ? 0 : list.convert(list.bounds, to: superview).maxY - frame.minY + 12 - list.safeAreaInsets.bottom
        let inset = max(0, covered)
        guard abs(list.contentInset.bottom - inset) > 0.5 else { return }
        list.contentInset.bottom = inset
        list.verticalScrollIndicatorInsets.bottom = inset
    }
}
