import UIKit

/// A page of something that can be locked on this device.
@MainActor
protocol LockedPage: UIViewController {
    var pageLock: ScopedLockTarget? { get }
    var pageLocks: ScopedLockService { get }
}

extension LockedPage {
    var pageLocks: ScopedLockService { .shared }
}

/// Holds a person's work in no text field, which closing it would lose.
@MainActor
protocol HoldsUnsavedWork: UIViewController {
    /// Whether the work can be dropped now; where it can't, the page says why.
    var mayDiscardWork: Bool { get }
    /// The person said to discard it: what is kept of it for another time goes too.
    func discardWork()
}

extension HoldsUnsavedWork {
    var mayDiscardWork: Bool { true }
    func discardWork() {}
}

extension PaperMarkupCanvasHostController: HoldsUnsavedWork {}
extension DocumentEditEditorPage: HoldsUnsavedWork {}

/// Knows whether what stands in its fields is saved or sent. Then closing it loses no words, though it may still be
/// written in.
@MainActor
protocol SavesItsWords: UIViewController {
    var wordsAreSaved: Bool { get }
}

extension DocumentEditEditorPage: SavesItsWords {}
extension PluginScreenViewController: SavesItsWords {}

/// A view that holds words outside an editable field, such as a comment whose save is under way.
@MainActor
protocol ViewHoldsUnsavedWords: UIView {
    var holdsUnsavedWords: Bool { get }
}

/// A lock covers a page inside its stack, and what the page presented lies over the window. That is noted here
/// with the pages it came from, and as one of their locks falls it closes. Where somebody writes or draws, or
/// where something of another's lies above it, it gets a cover of its own instead, until the unlock.
extension Router {
    private static let presentations = NSMapTable<UIViewController, Presentation>.weakToStrongObjects()

    /// `Router.present` does it by itself; whoever presents a page's content without it says so here. Returns false
    /// when a page it lies over is locked already: the caller must not present it (the person can tap again after
    /// unlocking). `under` is one more lock it goes with. `onClose` runs when a lock closes it, for whoever waits for
    /// its answer.
    @discardableResult
    static func note(
        _ presented: UIViewController, from presenter: UIViewController, under lock: ScopedLockTarget? = nil,
        onClose: (() -> Void)? = nil
    ) -> Bool {
        var pages = pages(around: presenter)
        if let lock { pages.append(PageOrigin(screen: nil, lock: lock, locks: .shared)) }
        guard !pages.isEmpty else {
            presentations.removeObject(forKey: presented)
            return true
        }
        let presentation = Presentation(presented, of: pages, onClose: onClose)
        guard !presentation.isLocked else {
            presentations.removeObject(forKey: presented)
            return false
        }
        presentations.setObject(presentation, forKey: presented)
        presentation.follow()
        return true
    }

    /// Whether a page `presented` was noted from is locked now: one that waited its turn must not open any more.
    static func isLocked(_ presented: UIViewController) -> Bool {
        presentations.object(forKey: presented)?.isLocked == true
    }

    /// A page something was opened from. `lock` as it was last, for a page that is gone or that a cover has taken
    /// apart since.
    struct PageOrigin {
        private(set) weak var screen: (any LockedPage)?
        private(set) var lock: ScopedLockTarget
        let locks: ScopedLockService
        @MainActor var isLocked: Bool { locks.isLocked(lock) }

        @MainActor fileprivate mutating func refresh() {
            if let lock = screen?.pageLock { self.lock = lock }
        }
    }

    /// The pages `presenter` is in, those it stands beside in a panel of theirs, shown, parked or kept hidden, and
    /// those that what it lies in was presented from.
    static func pages(around presenter: UIViewController) -> [PageOrigin] {
        var pages: [PageOrigin] = []
        let around: (UIViewController) -> UIViewController? = {
            ($0.parent as? PaneHostController)?.companionOwner(of: $0) ?? $0.parent
        }
        for screen in sequence(first: presenter, next: around) {
            if let page = screen as? any LockedPage, let lock = page.pageLock {
                pages.append(PageOrigin(screen: page, lock: lock, locks: page.pageLocks))
            }
            pages += presentations.object(forKey: screen)?.pages ?? []
            pages += (screen.parent as? PaneHostController)?.ownerPages(ofParked: screen) ?? []
            pages += (screen as? RouterNavigationController)?.hiddenBeside ?? []
        }
        for index in pages.indices { pages[index].refresh() }
        return pages
    }

    /// Whether something that `page` presented stays while the page is locked, and so still needs it.
    static func keepsOpen(from page: any LockedPage) -> Bool {
        presentations.objectEnumerator()?.contains { ($0 as? Presentation)?.stays(from: page) == true } == true
    }

    /// Whether somebody has unsaved words or drawings on a screen of `container`, which closing it would lose.
    static func holdsUnsavedWords(_ container: UIViewController) -> Bool { holdsWords(container, besidesSaved: false) }

    /// Whether closing `container` loses words, so that the person is asked first. An editor whose words are all saved
    /// is still written in (`holdsUnsavedWords`), but loses none.
    static func losesWords(_ container: UIViewController) -> Bool { holdsWords(container, besidesSaved: true) }

    private static func holdsWords(_ container: UIViewController, besidesSaved: Bool) -> Bool {
        let screens = [container] + ((container as? UINavigationController)?.viewControllers ?? [])
        return screens.contains { screen in
            if besidesSaved, (screen as? any SavesItsWords)?.wordsAreSaved == true { return false }
            return screen is any HoldsUnsavedWork
                || screen.viewIfLoaded.map { holdsWords($0, besidesSaved: besidesSaved) } == true
        }
    }

    /// Whether what `screen` holds can be dropped now; a page that can't says why.
    static func mayDiscardWork(on screen: UIViewController) -> Bool {
        holders(in: screen).allSatisfy(\.mayDiscardWork)
    }

    /// Drops what the pages of `screens` keep of their unsaved work, after the person said Discard. False, with nothing
    /// dropped, while one of them can't.
    @discardableResult
    static func discardWork(on screens: [UIViewController]) -> Bool {
        guard screens.allSatisfy(mayDiscardWork) else { return false }
        screens.flatMap(holders).forEach { $0.discardWork() }
        return true
    }

    private static func holders(in screen: UIViewController) -> [any HoldsUnsavedWork] {
        [screen as? any HoldsUnsavedWork].compactMap(\.self) + screen.children.flatMap(holders)
    }

    /// Whether `container` must not be closed now: what is being written or picked in the system's share sheet nobody
    /// here can see, or with `pluginPages`, a plugin's page, which covers itself and keeps what was typed and picked.
    static func mustNotClose(_ container: UIViewController, pluginPages: Bool = false) -> Bool {
        let screens = [container] + ((container as? UINavigationController)?.viewControllers ?? [])
        return screens.contains {
            $0 is UIActivityViewController || (pluginPages && $0 is PluginScreenViewController)
        }
    }

    /// The union of `holdsUnsavedWords` and `mustNotClose`.
    static func holdsWork(_ container: UIViewController, pluginPages: Bool = false) -> Bool {
        holdsUnsavedWords(container) || mustNotClose(container, pluginPages: pluginPages)
    }

    private static func holdsWords(_ view: UIView, besidesSaved: Bool) -> Bool {
        if view.isHidden { return false }
        if besidesSaved, (view.next as? any SavesItsWords)?.wordsAreSaved == true { return false }
        if let holder = view as? any ViewHoldsUnsavedWords, holder.holdsUnsavedWords { return true }
        if let text = view as? UITextView, text.isEditable, text.hasText { return true }
        if let field = view as? UITextField, !(field is UISearchTextField), field.hasText { return true }
        return view.subviews.contains { holdsWords($0, besidesSaved: besidesSaved) }
    }

    @MainActor
    private final class Presentation {
        private weak var container: UIViewController?
        private(set) var pages: [PageOrigin]
        private var cover: ScopedLockCoverViewController?
        /// What lies beside the cover and took touches.
        private var beside: [UIView] = []
        /// What had the keyboard or the drawing tools as the cover came.
        private weak var responder: UIResponder?
        private var onClose: (() -> Void)?

        init(_ container: UIViewController, of pages: [PageOrigin], onClose: (() -> Void)?) {
            (self.container, self.pages, self.onClose) = (container, pages, onClose)
        }

        /// Observed, not read in a page's pass: a page under a full-screen one has none.
        func follow() {
            withObservationTracking {
                for index in pages.indices {
                    pages[index].refresh()
                    _ = pages[index].isLocked
                }
            } onChange: { [weak self] in
                // Before the change lands; read again on the next turn.
                Task { @MainActor in
                    self?.follow()
                    self?.settle()
                }
            }
        }

        var isLocked: Bool { pages.contains(where: \.isLocked) }

        private func settle() {
            guard let container, !container.isBeingDismissed else { return }
            guard isLocked else { return uncover() }
            if container.isBeingPresented, let transition = container.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { [weak self] _ in self?.settle() }
                return
            }
            // One under it takes it along.
            for below in sequence(first: container, next: { $0.presentingViewController }).dropFirst()
            where below.isBeingDismissed || presentations.object(forKey: below)?.closes == true { return }
            if closes {
                for each in sequence(first: container, next: { $0.presentedViewController }) where !each.isBeingDismissed {
                    presentations.object(forKey: each)?.sayClosed()
                }
                return Router.dismiss(container)
            }
            coverUp()
        }

        private func sayClosed() {
            let said = onClose
            onClose = nil
            said?()
        }

        func stays(from page: any LockedPage) -> Bool {
            pages.contains { $0.screen === page } && container?.presentingViewController != nil && !closes
        }

        /// It goes, with all that lies above it. An alert always does: a name typed in it is no work to keep.
        private var closes: Bool {
            guard let container else { return false }
            return sequence(first: container, next: { $0.presentedViewController }).allSatisfy { each in
                presentations.object(forKey: each)?.isLocked == true
                    && (each is UIAlertController || !Router.holdsWork(each, pluginPages: true))
            }
        }

        private func coverUp() {
            guard cover == nil, let container, container.presentingViewController != nil,
                  !(((container as? UINavigationController)?.topViewController ?? container) is PluginScreenViewController),
                  let first = pages.first(where: \.isLocked) else { return }
            let target = ScopedLockTarget.joined(([first] + pages).map(\.lock)) ?? first.lock
            let cover = ScopedLockCoverViewController(target: target, title: String(localized: "Page"), locks: first.locks)
            if let holder = UIResponder.first, sequence(first: holder, next: { $0.next }).contains(where: { $0 === container }) {
                responder = holder
                holder.resignFirstResponder()
            }
            // Its view alone: a navigation controller takes no child but its screens.
            cover.view.frame = container.view.bounds
            cover.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.view.accessibilityViewIsModal = true
            // A navigation controller keeps its floating bars in front of any view beside them.
            cover.view.layer.zPosition = 1_000
            beside = container.view.subviews.filter(\.isUserInteractionEnabled)
            beside.forEach { $0.isUserInteractionEnabled = false }
            container.view.addSubview(cover.view)
            self.cover = cover
        }

        private func uncover() {
            guard let cover else { return }
            cover.view.removeFromSuperview()
            self.cover = nil
            beside.forEach { $0.isUserInteractionEnabled = true }
            beside = []
            responder?.becomeFirstResponder()
            responder = nil
        }
    }
}

extension UIResponder {
    private static weak var found: UIResponder?

    /// The first responder of the key window.
    fileprivate static var first: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(noteFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func noteFirstResponder() { Self.found = self }
}

extension PluginScreenViewController: LockedPage {
    var pageLock: ScopedLockTarget? { lockTarget(ofRow: nil) }
    var pageLocks: ScopedLockService { scopedLocks }
}

extension PlaceScreenController: LockedPage {
    var pageLock: ScopedLockTarget? { place.lockTarget }
}

extension WorkspaceDetailViewController: LockedPage {
    var pageLock: ScopedLockTarget? { lockTarget }
}

extension ChatViewController: LockedPage {
    var pageLock: ScopedLockTarget? {
        resolvedServerId.map { connection.scopedLocks.sessionTarget(serverId: $0, sessionId: sessionId, workspaceId: session?.workspaceId) }
    }
    var pageLocks: ScopedLockService { connection.scopedLocks }
}
