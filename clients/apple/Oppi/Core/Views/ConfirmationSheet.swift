import UIKit

/// Where an action sheet points when it pops over (iPad, regular width).
/// Every sheet and confirmation goes through `AlertAnchor`, so no screen
/// builds a popover source of its own.
@MainActor
enum AlertAnchor {
    /// Points the popover at `anchor` when it is in a window (the row that
    /// asked). Otherwise (the row scrolled away, a menu action with no row, a
    /// row that was never built) it is centered on the front-most view without an arrow,
    /// so the sheet always has a source. An alert, or a sheet on iPhone, has
    /// no popover and is left alone.
    ///
    /// `barItem` points it at a bar control instead — the editor's Done — the way
    /// a menu points at its own button; it wins over `anchor`.
    static func apply(
        to alert: UIAlertController,
        screen: UIViewController,
        anchor: UIView?,
        barItem: UIBarButtonItem? = nil
    ) {
        guard let popover = alert.popoverPresentationController else { return }
        if let barItem, let source = screen.shownAnchor(for: barItem) {
            popover.sourceItem = source
            return
        }
        if let anchor, anchor.window != nil {
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        } else {
            let host: UIView = Router.topPresenter(from: screen).view
            popover.sourceView = host
            popover.sourceRect = CGRect(x: host.bounds.midX, y: host.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
    }

    /// Presents `alert` from the front-most controller over `screen`.
    ///
    /// If a modal presentation or dismissal is already in flight over `screen`
    /// (for example, a sheet that just called `Router.finish`), waits until that
    /// transition ends before presenting instead of letting UIKit drop the
    /// alert. Runs `onPresented` once UIKit took the alert; when presentation
    /// cannot happen (the screen left its window or retries ran out), runs
    /// `onUnableToPresent`.
    ///
    /// It goes with the lock of the pages `screen` is in (`Router.note`): a lock
    /// that falls closes it, one that is there keeps it from opening, and either
    /// runs `onLocked`. `followsLocks` is false for a question that no page
    /// asks, such as one about a link from outside the app.
    static func present(
        _ alert: UIAlertController,
        from screen: UIViewController,
        anchor: UIView?,
        barItem: UIBarButtonItem? = nil,
        followsLocks: Bool = true,
        shouldPresent: @escaping @MainActor () -> Bool = { true },
        onPresented: (@MainActor () -> Void)? = nil,
        onUnableToPresent: (@MainActor () -> Void)? = nil,
        onLocked: (() -> Void)? = nil
    ) {
        if followsLocks, !Router.note(alert, from: screen, onClose: onLocked) {
            onLocked?()
            return
        }
        apply(to: alert, screen: screen, anchor: anchor, barItem: barItem)
        PendingPresentation(
            alert: alert,
            screen: screen,
            anchor: anchor,
            barItem: barItem,
            shouldPresent: shouldPresent,
            onPresented: onPresented,
            onUnableToPresent: onUnableToPresent
        ).attempt()
    }
}

/// Defers presenting an alert while a modal transition is in flight over its
/// screen, following the same transition-coordinator and bounded-retry approach
/// as `ErrorAlertPresenter`.
@MainActor
private final class PendingPresentation {
    private static let maxRetries = 40
    private static let retryInterval: Duration = .milliseconds(50)

    private enum Readiness {
        case ready(UIViewController)
        case wait(UIViewControllerTransitionCoordinator?)
        case unavailable
    }

    private let alert: UIAlertController
    private weak var screen: UIViewController?
    private weak var anchor: UIView?
    private weak var barItem: UIBarButtonItem?
    private let shouldPresent: @MainActor () -> Bool
    private let onPresented: (@MainActor () -> Void)?
    private var onUnableToPresent: (@MainActor () -> Void)?
    private var retries = 0

    init(
        alert: UIAlertController,
        screen: UIViewController,
        anchor: UIView?,
        barItem: UIBarButtonItem?,
        shouldPresent: @escaping @MainActor () -> Bool,
        onPresented: (@MainActor () -> Void)?,
        onUnableToPresent: (@MainActor () -> Void)?
    ) {
        self.alert = alert
        self.screen = screen
        self.anchor = anchor
        self.barItem = barItem
        self.shouldPresent = shouldPresent
        self.onPresented = onPresented
        self.onUnableToPresent = onUnableToPresent
    }

    func attempt() {
        guard shouldPresent() else {
            onUnableToPresent = nil
            return
        }
        guard let screen else {
            fail()
            return
        }
        switch readiness(for: screen) {
        case .ready(let presenter):
            // A lock fell while it waited, and has answered it.
            guard !Router.isLocked(alert) else {
                onUnableToPresent = nil
                return
            }
            AlertAnchor.apply(to: alert, screen: screen, anchor: anchor, barItem: barItem)
            presenter.present(alert, animated: true)
            if alert.presentingViewController != nil || alert.isBeingPresented {
                onUnableToPresent = nil
                onPresented?()
                return
            }
            retry(after: presenter.transitionCoordinator ?? presenter.presentedViewController?.transitionCoordinator)
        case .wait(let coordinator):
            retry(after: coordinator)
        case .unavailable:
            fail()
        }
    }

    private func readiness(for screen: UIViewController) -> Readiness {
        var holder = screen
        while let parent = holder.parent { holder = parent }
        if screen.isBeingDismissed || holder.isBeingDismissed {
            return .unavailable
        }
        if let coordinator = screen.transitionCoordinator
            ?? screen.navigationController?.transitionCoordinator
            ?? holder.transitionCoordinator {
            return .wait(coordinator)
        }
        guard let window = screen.viewIfLoaded?.window ?? holder.viewIfLoaded?.window,
              let root = window.rootViewController else {
            if screen.isBeingPresented || holder.isBeingPresented {
                return .wait(screen.transitionCoordinator ?? holder.transitionCoordinator)
            }
            return .unavailable
        }
        if root.isBeingPresented || root.isBeingDismissed {
            return .wait(root.transitionCoordinator)
        }
        var top = root
        while let presented = top.presentedViewController {
            if presented.isBeingPresented || presented.isBeingDismissed {
                return .wait(presented.transitionCoordinator ?? top.transitionCoordinator)
            }
            if let coordinator = presented.transitionCoordinator {
                return .wait(coordinator)
            }
            top = presented
        }
        if let coordinator = top.transitionCoordinator {
            return .wait(coordinator)
        }
        return .ready(top)
    }

    private func retry(after coordinator: UIViewControllerTransitionCoordinator?) {
        guard retries < Self.maxRetries else {
            fail()
            return
        }
        retries += 1
        // `animate` returns false when the coordinator has nothing to wait on.
        // Dispatch to the next main turn after completion so UIKit has finished
        // clearing `presentedViewController`.
        if let coordinator,
           coordinator.animate(alongsideTransition: nil, completion: { _ in
               Task { @MainActor in self.attempt() }
           }) {
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.retryInterval)
            self.attempt()
        }
    }

    private func fail() {
        let callback = onUnableToPresent
        onUnableToPresent = nil
        callback?()
    }
}

/// What the person is asked before something that can't be undone runs: an
/// alert, or an action sheet that anchors to the asking row as a popover on
/// iPad. The action runs only after the person confirms. This is the one
/// confirmation; screens describe it and call `present(from:anchor:)`.
struct Confirmation {
    enum Style { case alert, actionSheet }

    /// A further way out, after the confirming action and before Cancel: the
    /// answer that is neither "do it" nor "never mind" (Discard Changes).
    struct AdditionalAction {
        var title: String
        var identifier: String?
        var style: UIAlertAction.Style = .default
        var handler: () -> Void
    }

    var title: String
    var message: String?
    /// The confirming button.
    var actionTitle: String
    var style: Style = .actionSheet
    /// The confirming button reads as destructive; false for a plain default button.
    var isDestructive = true
    var cancelTitle = String(localized: "Cancel")
    /// Makes the confirming button the alert's bold, preferred one.
    var prefersAction = false
    /// Makes the cancel button the preferred one: a notice whose main answer is to carry on (Got it).
    var prefersCancel = false
    /// The confirming button's accessibility identifier, for a test to find it.
    var actionIdentifier: String?
    /// The cancel button's accessibility identifier, for a test to find it.
    var cancelIdentifier: String?
    /// Extra answers between the confirming button and Cancel, in order.
    var additionalActions: [AdditionalAction] = []
    /// Whether it goes with the lock of the page that asks (`AlertAnchor.present`).
    var followsLocks = true

    /// The person's answer to an async confirmation (`askResult`).
    enum AskResult: Equatable, Sendable {
        /// The confirming button (`actionTitle`) was chosen.
        case confirmed
        /// An entry in `additionalActions` at this index was chosen.
        case additional(Int)
        /// Cancel was chosen, the task was cancelled, or the alert could not present.
        case cancelled
    }

    @MainActor
    private func buildAlert(
        onConfirm: @escaping () -> Void,
        onAdditional: ((Int) -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) -> UIAlertController {
        let alert = UIAlertController(
            title: title,
            message: message,
            preferredStyle: style == .alert ? .alert : .actionSheet
        )
        let confirm = UIAlertAction(title: actionTitle, style: isDestructive ? .destructive : .default) { _ in
            onConfirm()
        }
        confirm.accessibilityIdentifier = actionIdentifier
        alert.addAction(confirm)
        for (index, additional) in additionalActions.enumerated() {
            let action = UIAlertAction(title: additional.title, style: additional.style) { _ in
                additional.handler()
                onAdditional?(index)
            }
            action.accessibilityIdentifier = additional.identifier
            alert.addAction(action)
        }
        let cancel = UIAlertAction(title: cancelTitle, style: .cancel) { _ in onCancel?() }
        cancel.accessibilityIdentifier = cancelIdentifier
        alert.addAction(cancel)
        if prefersAction { alert.preferredAction = confirm }
        if prefersCancel { alert.preferredAction = cancel }
        return alert
    }

    /// Presents the confirmation over `screen`. `anchor` is where an action
    /// sheet points on iPad: the row that asked, or nil when nothing does (it
    /// then centers on the screen). It is required so every call decides, and
    /// a row that is not in a window never leaves a popover without a source.
    ///
    /// - Parameters:
    ///   - onConfirm: runs after the person confirms.
    ///   - onCancel: runs when the person cancels, also when a popover is
    ///     dismissed with a tap outside it, and when a lock closes the
    ///     confirmation or keeps it from opening.
    ///   - onPresented: runs once UIKit took the confirmation.
    ///   - onUnableToPresent: runs when presentation cannot happen (the screen
    ///     is dismissing, left its window, or retries ran out).
    /// - Returns: the controller, so a screen can refuse to stack a second one.
    @MainActor
    @discardableResult
    func present(
        from screen: UIViewController,
        anchor: UIView?,
        barItem: UIBarButtonItem? = nil,
        onConfirm: @escaping () -> Void,
        onCancel: (() -> Void)? = nil,
        onPresented: (@MainActor () -> Void)? = nil,
        onUnableToPresent: (@MainActor () -> Void)? = nil
    ) -> UIAlertController {
        let alert = buildAlert(onConfirm: onConfirm, onCancel: onCancel)
        AlertAnchor.present(
            alert,
            from: screen,
            anchor: anchor,
            barItem: barItem,
            followsLocks: followsLocks,
            onPresented: onPresented,
            onUnableToPresent: onUnableToPresent,
            onLocked: onCancel
        )
        return alert
    }

    /// Presents the confirmation over `screen` (waiting for any transition in
    /// flight to finish) and suspends until the person chooses an action or
    /// cancels. Cancelling the surrounding task dismisses the alert and returns
    /// `.cancelled`; if presentation cannot happen, resolves `.cancelled`
    /// rather than hanging.
    @MainActor
    func askResult(
        from screen: UIViewController,
        anchor: UIView? = nil,
        barItem: UIBarButtonItem? = nil
    ) async -> AskResult {
        final class AnswerBox: @unchecked Sendable {
            var continuation: CheckedContinuation<AskResult, Never>?
            weak var alert: UIAlertController?
            var finished = false

            @MainActor
            func resolve(_ value: AskResult) {
                guard !finished else { return }
                finished = true
                let cont = continuation
                continuation = nil
                alert = nil
                cont?.resume(returning: value)
            }

            @MainActor
            func cancel() {
                guard !finished else { return }
                alert?.dismiss(animated: false)
                resolve(.cancelled)
            }
        }

        let box = AnswerBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                box.continuation = continuation
                let alert = buildAlert(
                    onConfirm: { box.resolve(.confirmed) },
                    onAdditional: { index in box.resolve(.additional(index)) },
                    onCancel: { box.resolve(.cancelled) }
                )
                box.alert = alert
                AlertAnchor.present(
                    alert,
                    from: screen,
                    anchor: anchor,
                    barItem: barItem,
                    followsLocks: followsLocks,
                    shouldPresent: { !box.finished },
                    onUnableToPresent: { box.resolve(.cancelled) },
                    onLocked: { box.resolve(.cancelled) }
                )
            }
        } onCancel: {
            Task { @MainActor in box.cancel() }
        }
    }

    /// Presents the confirmation over `screen` and suspends until the person
    /// confirms (`true`) or cancels (`false`). Cancelling the surrounding task
    /// dismisses the alert and returns `false`.
    @MainActor
    func ask(
        from screen: UIViewController,
        anchor: UIView? = nil,
        barItem: UIBarButtonItem? = nil
    ) async -> Bool {
        await askResult(from: screen, anchor: anchor, barItem: barItem) == .confirmed
    }
}

/// An alert that asks for one line of text (a name), with a default button
/// that hands it back and Cancel. The one text prompt: screens describe it and
/// call `present(from:onSubmit:)`, so none builds a `UIAlertController` for it.
struct TextPrompt {
    var title: String
    var message: String?
    var placeholder = ""
    /// What the field starts with.
    var text = ""
    /// The default button.
    var actionTitle: String
    var cancelTitle = String(localized: "Cancel")
    var fieldIdentifier: String?
    var actionIdentifier: String?
    /// `.URL` also turns off autocorrection and capitals, for a name like `rex.tail1234.ts.net`.
    var keyboardType: UIKeyboardType = .default

    /// Presents the prompt over `screen`. `onSubmit` gets the field's text, as typed;
    /// `onCancel` runs when the person cancels or a lock closes it, so a caller
    /// waiting on an answer never waits forever.
    /// - Returns: the controller, so a screen can refuse to stack a second one.
    @MainActor
    @discardableResult
    func present(from screen: UIViewController, onSubmit: @escaping (String) -> Void, onCancel: (() -> Void)? = nil) -> UIAlertController {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = placeholder
            field.text = text
            field.accessibilityIdentifier = fieldIdentifier
            field.keyboardType = keyboardType
            if keyboardType == .URL {
                field.autocorrectionType = .no
                field.autocapitalizationType = .none
            }
        }
        let submit = UIAlertAction(title: actionTitle, style: .default) { [weak alert] _ in
            onSubmit(alert?.textFields?.first?.text ?? "")
        }
        submit.accessibilityIdentifier = actionIdentifier
        alert.addAction(submit)
        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in onCancel?() })
        alert.preferredAction = submit
        guard Router.note(alert, from: screen, onClose: onCancel) else {
            onCancel?()
            return alert
        }
        Router.topPresenter(from: screen).present(alert, animated: true)
        return alert
    }
}
