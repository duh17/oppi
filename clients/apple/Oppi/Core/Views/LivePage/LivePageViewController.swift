import UIKit

/// An embedded page over the whole screen: the very page that ran in the document, which it goes
/// back to with whatever was done in it. Here the page scrolls, zooms and drags itself.
@MainActor
final class LivePageViewController: UIViewController {
    private let center: LivePageCenter
    private weak var spot: (any LivePageSpot)?
    private var host: LivePageHost?
    private var opening: Task<Void, Never>?
    private let stateView = UIContentUnavailableView(loadState: .loading(nil))

    static func present(title: String, spot: any LivePageSpot, center: LivePageCenter, from presenter: UIViewController) {
        let screen = LivePageViewController(title: title, spot: spot, center: center)
        Router.present(screen, presentation: .fullScreen.inNavigation(), from: presenter)
    }

    init(title: String, spot: any LivePageSpot, center: LivePageCenter) {
        self.spot = spot
        self.center = center
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { giveBack() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "livePage.screen"
        view.backgroundColor = ThemeRuntimeState.currentPalette().ui.bg
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        navigationItem.rightBarButtonItem?.accessibilityIdentifier = "livePage.done"
        stateView.frame = view.bounds
        stateView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(stateView)
        // Read, it is kept: each move of the keyboard lays this view out.
        view.keyboardLayoutGuide.usesBottomSafeArea = true
        open()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        var frame = view.bounds.inset(by: view.safeAreaInsets)
        frame.size.height = max(0, min(frame.maxY, view.keyboardLayoutGuide.layoutFrame.minY) - frame.minY)
        host?.webView.frame = frame
        surround()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || isMovingFromParent { giveBack() }
    }

    private func open() {
        stateView.isHidden = false
        apply(.loading(nil))
        opening = Task { [weak self, center, weak spot] in
            guard let spot else { self?.fail(); return }
            do {
                guard let host = try await center.enterFullScreen(spot) else { self?.fail(); return }
                guard let self, !Task.isCancelled else { return center.leaveFullScreen(host) }
                take(host)
            } catch {
                self?.fail()
            }
        }
    }

    private func take(_ host: LivePageHost) {
        self.host = host
        host.onEvent = { [weak self, weak host, center] event in
            switch event {
            case .drawn:
                self?.stateView.isHidden = true
                host?.webView.alpha = 1
            case .height, .asked, .field, .noField: break
            case .ended, .stuck:
                if let host {
                    host.webView.removeFromSuperview()
                    if event == .stuck { center.stuck(host) } else { center.ended(host) }
                }
                self?.host = nil
                self?.fail()
            }
        }
        host.onFullScreen = { [weak self] isAsked in
            guard !isAsked, let self else { return false }
            Router.finish(self)
            return true
        }
        host.show(in: view, at: .fullScreen)
        host.webView.autoresizingMask = []
        host.webView.alpha = 1
        view.setNeedsLayout()
        host.start()
        stateView.isHidden = host.isDrawn
    }

    private func surround() {
        guard let host else { return }
        host.surround {
            $0.isDark = traitCollection.userInterfaceStyle == .dark
            $0.isFullScreen = true
            $0.width = host.webView.bounds.width
            $0.height = host.webView.bounds.height
        }
    }

    private func fail() {
        stateView.isHidden = false
        apply(.failed(title: String(localized: "Can\u{2019}t Show This Page"), message: "", retry: RetryAction { [weak self] in self?.open() }))
    }

    private func apply(_ state: LoadState) {
        let palette = ThemeRuntimeState.currentPalette()
        stateView.configuration = UIContentUnavailableConfiguration.loadState(state, palette: palette, background: palette.ui.bg)
    }

    private func giveBack() {
        opening?.cancel()
        guard let host else { return }
        self.host = nil
        host.webView.removeFromSuperview()
        center.leaveFullScreen(host)
    }
}
