import UIKit

/// What a chat view's drawer needs from its chat (`ExtensionSurfaceDrawerActions.chatViews`): the
/// view's real page (`PluginScreenViewController`, a child of the chat while the drawer is open),
/// how tall the drawer may grow, and the drawer's menu.
@MainActor
struct ChatViewDrawerHost {
    /// The chat, which holds the page as its child.
    weak var parent: UIViewController?
    /// The page of a pill's view. `collapse` closes the drawer: the page's own way out when its
    /// view goes or an action pops it. Nil while the chat is out of its window.
    let makePage: (_ pill: ChatViewPill, _ collapse: @escaping () -> Void) -> PluginScreenViewController?
    /// The drawer's tallest for a pill's view, from its `size`.
    let maxHeight: (_ pill: ChatViewPill) -> CGFloat
    /// The drawer's menu: Open in Side Pane (Open Full Screen without one), and Pin or Unpin.
    let menu: (_ pill: ChatViewPill) -> UIMenu
}

/// A chat view's drawer body: its page, hosted as the chat's child while the drawer is in the
/// window, as tall as the page's rows up to the view's cap, and scrolling past it.
final class ChatViewDrawerBody: UIView {
    private var page: PluginScreenViewController?
    private var host: ChatViewDrawerHost?
    private var pill: ChatViewPill?
    private var collapse: (() -> Void)?
    /// The drawer's menu and collapse, which the page draws on its first header line.
    private var controls: UIView?
    private lazy var height = heightAnchor.constraint(equalToConstant: 120)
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
        fit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        mountIfNeeded()
    }

    private func mountIfNeeded() {
        guard page == nil, window != nil, let pill, let host, let parent = host.parent, let collapse,
              let page = host.makePage(pill, collapse) else { return }
        page.topTrailingControls = controls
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
        // The drawer is as tall as the page's rows: it grows as they arrive, up to the cap.
        contentObservation = page.collectionView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.fit() }
        }
    }

    private func fit() {
        guard let page else { return }
        let list = page.collectionView
        let content = list.contentSize.height + list.adjustedContentInset.top + list.adjustedContentInset.bottom
        let next = min(max(content, 88), maxHeight)
        if abs(height.constant - next) > 0.5 { height.constant = next }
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
