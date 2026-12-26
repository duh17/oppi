import UIKit

/// The confirm between a web page's outside link and the app's opener: WebKit cannot tell a page
/// script's click from a tap, so the person reads the full address first. A page that keeps
/// clicking can't stack confirms, and after Cancel it gets none until the next load.
@MainActor
final class WebLinkConfirm {
    private enum State {
        /// The next link gets a confirm.
        case ready
        /// A confirm is on screen.
        case asking
        /// The person cancelled one; no more this load.
        case refused
    }

    private var state = State.ready
    /// Counts loads, so an old confirm's answer never affects a newer load.
    private(set) var load: UInt64 = 0

    /// The page loads anew. `preserveRefusal` for a load the person did not ask for.
    func beginLoad(preserveRefusal: Bool = false) {
        load &+= 1
        if state != .asking && !(preserveRefusal && state == .refused) { state = .ready }
    }

    /// Asks about `url` over `screen`, and runs `onOpen` if the person opens it, else `onRefuse`, also when it can't ask.
    func ask(
        _ url: URL, isWhole: Bool = false, from screen: UIViewController, onRefuse: @escaping @MainActor () -> Void = {}, onOpen: @escaping @MainActor () -> Void
    ) {
        guard state == .ready else { return onRefuse() }
        let asked = load
        state = .asking
        SandboxWebHost.externalLinkConfirmation(for: url, isWhole: isWhole).present(
            from: screen,
            anchor: nil,
            onConfirm: { [weak self] in
                guard let self else { return }
                state = .ready
                if load == asked { onOpen() } else { onRefuse() }
            },
            onCancel: { [weak self] in
                guard let self else { return }
                state = load == asked ? .refused : .ready
                onRefuse()
            },
            onUnableToPresent: { [weak self] in
                self?.state = .ready
                onRefuse()
            }
        )
    }
}
