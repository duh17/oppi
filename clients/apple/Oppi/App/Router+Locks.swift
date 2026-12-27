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
protocol HoldsUnsavedWork: UIViewController {}

extension PaperMarkupCanvasHostController: HoldsUnsavedWork {}
extension DocumentEditEditorPage: HoldsUnsavedWork {}

/// A lock covers a page inside its stack, and what the page presented lies over the window. That is noted here
/// with the pages it came from, and as one of their locks falls it closes. Where somebody writes or draws, or
/// where something of another's lies above it, it gets a cover of its own instead, until the unlock.
extension Router {
    private static let presentations = NSMapTable<UIViewController, Presentation>.weakToStrongObjects()

    /// `Router.present` does it by itself; whoever presents a page's content without it says so here.
    static func note(_ presented: UIViewController, from presenter: UIViewController) {
        let pages = Presentation.pages(from: presenter) { presentations.object(forKey: $0) }
        guard !pages.isEmpty else { return presentations.removeObject(forKey: presented) }
        let presentation = Presentation(presented, of: pages)
        presentations.setObject(presentation, forKey: presented)
        presentation.follow()
    }

    /// Whether something that `page` presented stays while the page is locked, and so still needs it.
    static func keepsOpen(from page: any LockedPage) -> Bool {
        presentations.objectEnumerator()?.contains { ($0 as? Presentation)?.stays(from: page) == true } == true
    }

    @MainActor
    private final class Presentation {
        /// `lock` as it was last, for a page that a cover has taken apart since.
        struct Page {
            weak var screen: (any LockedPage)?
            var lock: ScopedLockTarget
            let locks: ScopedLockService
            @MainActor var isLocked: Bool { locks.isLocked(lock) }
        }

        private weak var container: UIViewController?
        private var pages: [Page]
        private var cover: ScopedLockCoverViewController?
        /// What lies beside the cover and took touches.
        private var beside: [UIView] = []
        /// What had the keyboard or the drawing tools as the cover came.
        private weak var responder: UIResponder?

        init(_ container: UIViewController, of pages: [Page]) {
            (self.container, self.pages) = (container, pages)
        }

        /// The pages `presenter` is in, and those that what it lies in was presented from.
        static func pages(from presenter: UIViewController, noted: (UIViewController) -> Presentation?) -> [Page] {
            var pages: [Page] = []
            for screen in sequence(first: presenter, next: { $0.parent }) {
                if let page = screen as? any LockedPage, let lock = page.pageLock {
                    pages.append(Page(screen: page, lock: lock, locks: page.pageLocks))
                }
                pages += noted(screen)?.pages ?? []
            }
            return pages
        }

        /// Observed, not read in a page's pass: a page under a full-screen one has none.
        func follow() {
            withObservationTracking {
                for index in pages.indices {
                    if let lock = pages[index].screen?.pageLock { pages[index].lock = lock }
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

        private var isLocked: Bool { pages.contains(where: \.isLocked) }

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
            if closes { return Router.dismiss(container) }
            coverUp()
        }

        func stays(from page: any LockedPage) -> Bool {
            pages.contains { $0.screen === page } && container?.presentingViewController != nil && !closes
        }

        /// It goes, with all that lies above it.
        private var closes: Bool {
            guard let container else { return false }
            return sequence(first: container, next: { $0.presentedViewController }).allSatisfy { each in
                presentations.object(forKey: each)?.isLocked == true && !Self.holdsWork(each)
            }
        }

        private static func holdsWork(_ container: UIViewController) -> Bool {
            let screens = [container] + ((container as? UINavigationController)?.viewControllers ?? [])
            // A plugin's page covers itself and keeps what was typed and picked.
            return screens.contains { $0 is any HoldsUnsavedWork || $0 is PluginScreenViewController || $0.viewIfLoaded.map(holdsWords) == true }
        }

        private static func holdsWords(_ view: UIView) -> Bool {
            if view.isHidden { return false }
            if let text = view as? UITextView, text.isEditable, text.hasText { return true }
            if let field = view as? UITextField, !(field is UISearchTextField), field.hasText { return true }
            return view.subviews.contains(where: holdsWords)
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
