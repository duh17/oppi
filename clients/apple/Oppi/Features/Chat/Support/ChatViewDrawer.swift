import UIKit

/// What a chat view's drawer needs from its chat (`ExtensionSurfaceDrawerActions.chatViews`): the
/// view's real page (`PluginScreenViewController`, a child of the chat while the drawer is open),
/// how tall the drawer may grow, and the way to the page's own screen.
@MainActor
struct ChatViewDrawerHost {
    /// The chat, which holds the page as its child.
    weak var parent: UIViewController?
    /// The page of a pill's view. `collapse` closes the drawer: the page's own way out when its
    /// view goes or an action pops it. Nil while the chat is out of its window.
    let makePage: (_ pill: ChatViewPill, _ collapse: @escaping () -> Void) -> PluginScreenViewController?
    /// The drawer's tallest for a pill's view, from its `size`.
    let maxHeight: (_ pill: ChatViewPill) -> CGFloat
    /// Opens a pill's view on its own screen, beside the chat where it has a side pane (`opensBeside`)
    /// and full screen elsewhere; the drawer closes, so the page shows once.
    let open: (_ pill: ChatViewPill) -> Void
    /// Whether `open` puts the page in the chat's side pane.
    let opensBeside: () -> Bool
}

/// A chat view's drawer body: its page, hosted as the chat's child while the drawer is in the
/// window, as tall as the page's rows up to the view's cap, and scrolling past it. The drawer
/// stands on the composer, so the room above the composer caps it too: its height gives way
/// before the chat's footer reaches past the top of the chat (`ChatViewController`'s footer limit).
final class ChatViewDrawerBody: UIView {
    private var page: PluginScreenViewController?
    private var host: ChatViewDrawerHost?
    private var pill: ChatViewPill?
    private var collapse: (() -> Void)?
    /// The drawer's way to the page's own screen, which the page draws on its first header line.
    private var controls: UIView?
    /// The rows' height up to the cap. Below the footer's top limit (749), as a capped drawer
    /// body's hug is (`CappedScrollView`): where the chat has less room, the page scrolls.
    private lazy var height: NSLayoutConstraint = {
        let height = heightAnchor.constraint(equalToConstant: 120)
        height.priority = .defaultLow - 1
        return height
    }()
    private var contentObservation: NSKeyValueObservation?
    private var maxHeight: CGFloat = 320

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        height.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The pill the drawer shows, the chat it opens through, and the drawer's controls for the
    /// page's first header line; the page mounts once the drawer is in the window.
    func apply(
        _ pill: ChatViewPill, host: ChatViewDrawerHost?, controls: UIView?, collapse: @escaping () -> Void
    ) {
        self.pill = pill
        self.host = host
        self.controls = controls
        self.collapse = collapse
        if let host { maxHeight = host.maxHeight(pill) }
        mountIfNeeded()
        setNeedsUpdateConstraints()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        mountIfNeeded()
    }

    private func mountIfNeeded() {
        guard page == nil, window != nil, let pill, let host, let parent = host.parent, let collapse,
              let page = host.makePage(pill, collapse) else { return }
        page.topTrailingControls = controls
        // The composer under the drawer already stands on the keyboard. A list that ended at the
        // keyboard would make the page's own keyboard guide, which follows the window's bottom and
        // pulls the drawer down to it, squeezing the composer off the screen.
        page.endsAtKeyboard = false
        // The drawer updates live on its watch; a pull-to-refresh control inside the floating
        // drawer is redundant and fights the scroll view during a downward pull.
        page.allowsPullToRefresh = false
        parent.addChild(page)
        page.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page.view)
        NSLayoutConstraint.activate([
            page.view.topAnchor.constraint(equalTo: topAnchor),
            page.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            page.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        page.didMove(toParent: parent)
        self.page = page
        // The drawer is as tall as the page's rows: it grows as they arrive, up to the cap. The
        // list reports its size from inside its own update pass (a snapshot applied, its rows
        // measuring themselves), so the height follows in the next constraints pass, never
        // changing the list's layout from inside that pass.
        contentObservation = page.collectionView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateConstraints() }
        }
    }

    /// As tall as the page's rows, however few: a folded section alone is its header. Until the list
    /// has laid out rows, the drawer keeps the height it has. The height is whole device pixels
    /// (`ceiledToPixel`), so the list it sizes never stands between two of them.
    override func updateConstraints() {
        if let page, page.collectionView.contentSize.height > 0 {
            let list = page.collectionView
            let content = list.contentSize.height + list.adjustedContentInset.top + list.adjustedContentInset.bottom
            let next = min(content, maxHeight).ceiledToPixel(scale: traitCollection.displayScale)
            if abs(height.constant - next) > 0.5 { height.constant = next }
        }
        super.updateConstraints()
    }

    /// The drawer closed: the page leaves the chat, which ends its watch.
    func unmount() {
        contentObservation = nil
        guard let page else { return }
        page.willMove(toParent: nil)
        page.view.removeFromSuperview()
        page.removeFromParent()
        self.page = nil
    }
}

/// How tall a chat view's drawer may grow, by its `size`.
enum ChatViewDrawerMetrics {
    static func maxHeight(_ size: ChatViewSize) -> CGFloat {
        switch size {
        case .narrow: 220
        case .regular: 320
        case .wide: 440
        }
    }
}
