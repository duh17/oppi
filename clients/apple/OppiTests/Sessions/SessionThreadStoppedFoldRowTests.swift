import Testing
import UIKit
@testable import Oppi

/// The "N Stopped" row of an open thread, drawn by the real session list: one button whose touch and
/// accessibility activation reach the same owner action, with a stable scoped identifier and an
/// Expanded/Collapsed value that a reused cell does not carry over.
@MainActor
@Suite("Stopped fold row")
struct SessionThreadStoppedFoldRowTests {
    private func makeList(
        toggled: @escaping (SessionThreadStoppedFold) -> Void,
        opened: @escaping (Session) -> Void = { _ in }
    ) -> (list: SessionListCollection<Int, Int, Int, Int>, window: UIWindow) {
        let actions = SessionListRowActions(
            open: opened,
            toggleThread: { _ in },
            toggleStoppedMembers: toggled,
            stop: { _ in },
            resume: { _ in },
            delete: { _ in nil },
            lockTarget: { _ in nil }
        )
        let list = SessionListCollection<Int, Int, Int, Int>(
            root: makeTestAppRoot(),
            appearance: .plain,
            actions: actions,
            iconAssetCache: { nil },
            configureRow: { _, _ in },
            onToggle: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        let controller = UIViewController()
        list.collectionView.frame = window.bounds
        controller.view.addSubview(list.collectionView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return (list, window)
    }

    private func apply(
        _ folds: [SessionThreadStoppedFold],
        depth: Int = 1,
        to list: SessionListCollection<Int, Int, Int, Int>,
        in window: UIWindow
    ) {
        var snapshot = SessionListCollection<Int, Int, Int, Int>.Snapshot()
        snapshot.appendSection(0)
        for (index, fold) in folds.enumerated() {
            let entry = SessionListEntry(
                session: Session(
                    id: fold.rootId, workspaceId: "w", name: fold.rootId, status: .ready,
                    createdAt: Date(timeIntervalSince1970: 0), lastActivity: Date(timeIntervalSince1970: 1),
                    messageCount: 0, tokens: TokenUsage(input: 0, output: 0), cost: 0
                ),
                thread: nil, outsideRoot: nil, depth: depth, stoppedFold: fold
            )
            snapshot.append(sessions: [entry], to: 0, item: { _ in index }, content: { _ in nil })
        }
        list.apply(snapshot)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        list.collectionView.layoutIfNeeded()
    }

    private func control(at item: Int, in list: SessionListCollection<Int, Int, Int, Int>) throws
        -> SessionListFoldControl {
        let cell = try #require(list.collectionView.cellForItem(at: IndexPath(item: item, section: 0)))
        return try #require(cell.firstSubview(ofType: SessionListFoldControl.self))
    }

    @Test func touchAndAccessibilityActivationRunTheSameOwnerAction() throws {
        var toggled: [SessionThreadStoppedFold] = []
        var opened: [String] = []
        let (list, window) = makeList(toggled: { toggled.append($0) }, opened: { opened.append($0.id) })
        let fold = SessionThreadStoppedFold(rootId: "root-a", count: 3, isOpen: false)
        apply([fold], to: list, in: window)

        let button = try control(at: 0, in: list)
        #expect(button.accessibilityIdentifier == "thread.stopped.root-a")
        #expect(button.accessibilityLabel == "3 Stopped")
        #expect(button.accessibilityValue == "Collapsed")
        #expect(button.accessibilityTraits.contains(.button))
        #expect(button.isAccessibilityElement)

        button.sendActions(for: .touchUpInside)
        #expect(button.accessibilityActivate())
        #expect(toggled == [fold, fold], "A touch and VoiceOver activation both reach the owner action")

        // The list never selects the row, so a tap cannot also open the root's chat.
        let indexPath = IndexPath(item: 0, section: 0)
        #expect(list.collectionView.delegate?.collectionView?(list.collectionView, shouldHighlightItemAt: indexPath) == false)
        #expect(opened.isEmpty)
    }

    /// Whether `cell` has the separator constraint that starts its separator at `control`'s leading edge.
    private func hasSeparatorConstraint(cell: UICollectionViewListCell, control: UIView) -> Bool {
        func views(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(views) }
        return views(cell).flatMap(\.constraints).contains { constraint in
            let items = [constraint.firstItem, constraint.secondItem].compactMap { $0 }
            let startsAtGuide = items.contains { ($0 as AnyObject) === cell.separatorLayoutGuide }
            let pinsToControl = items.contains { ($0 as AnyObject) === control }
            return constraint.isActive && startsAtGuide && pinsToControl
        }
    }

    @Test func aCardsFoldAlignsItsSeparatorWithTheCompactRows() throws {
        let (list, window) = makeList(toggled: { _ in })
        defer { window.isHidden = true }
        let fold = SessionThreadStoppedFold(rootId: "lead", count: 1, isOpen: false)
        apply([fold], depth: 2, to: list, in: window)
        let cardCell = try #require(list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? UICollectionViewListCell)
        #expect(hasSeparatorConstraint(cell: cardCell, control: try control(at: 0, in: list)))

        apply([fold], depth: 1, to: list, in: window)
        let threadCell = try #require(list.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? UICollectionViewListCell)
        #expect(!hasSeparatorConstraint(cell: threadCell, control: try control(at: 0, in: list)),
                "A thread-level fold keeps its separator as today")
    }

    @Test func aCardsFoldCountsDoneStoppedAndErrorsByStatusWord() {
        let all = SessionThreadStoppedFold(rootId: "lead", count: 2, errors: 1, isOpen: false, done: 12)
        #expect(SessionListFoldRow.stoppedMembers(all, depth: 2).title == "12 Done · 2 Stopped · 1 Error")
        let doneOnly = SessionThreadStoppedFold(rootId: "lead", count: 0, errors: 0, isOpen: false, done: 1)
        #expect(SessionListFoldRow.stoppedMembers(doneOnly, depth: 2).title == "1 Done")
        let stoppedOnly = SessionThreadStoppedFold(rootId: "lead", count: 2, errors: 0, isOpen: false)
        #expect(SessionListFoldRow.stoppedMembers(stoppedOnly, depth: 2).title == "2 Stopped")
        let thread = SessionThreadStoppedFold(rootId: "root", count: 2, errors: 2, isOpen: false)
        #expect(SessionListFoldRow.stoppedMembers(thread, depth: 1).title == "2 Stopped · 2 Errors",
                "A thread-level fold keeps its label")
    }

    @Test func aCardsFoldAnnouncesTheLeadsStoppedSessions() throws {
        let (list, window) = makeList(toggled: { _ in })
        defer { window.isHidden = true }
        apply([SessionThreadStoppedFold(rootId: "lead", count: 1, isOpen: false)], depth: 2, to: list, in: window)
        let closed = try control(at: 0, in: list)
        #expect(closed.accessibilityHint == "Shows the lead's stopped sessions")

        apply([SessionThreadStoppedFold(rootId: "lead", count: 1, isOpen: true)], depth: 2, to: list, in: window)
        let open = try control(at: 0, in: list)
        #expect(open.accessibilityHint == "Hides the lead's stopped sessions")

        apply([SessionThreadStoppedFold(rootId: "root", count: 1, isOpen: true)], depth: 1, to: list, in: window)
        let thread = try control(at: 0, in: list)
        #expect(thread.accessibilityHint == "Hides the thread's stopped sessions", "A thread-level fold keeps its hint")
    }

    @Test func aReusedCellTakesTheNewFoldsIdentityValueAndAction() throws {
        var toggled: [SessionThreadStoppedFold] = []
        let (list, window) = makeList(toggled: { toggled.append($0) })
        apply([SessionThreadStoppedFold(rootId: "root-a", count: 3, isOpen: false)], to: list, in: window)
        let before = try control(at: 0, in: list)
        #expect(before.accessibilityValue == "Collapsed")

        // The same item now stands for another thread's open fold, whose other stopped sessions sit in its
        // leads' cards, and which holds two that stopped on an error: counted apart, as the thread card does.
        let next = SessionThreadStoppedFold(rootId: "root-b", count: 8, errors: 2, isOpen: true, othersInCards: true)
        apply([next], to: list, in: window)

        let after = try control(at: 0, in: list)
        #expect(after.accessibilityIdentifier == "thread.stopped.root-b")
        #expect(after.accessibilityLabel == "8 Other Stopped · 2 Errors")
        #expect(after.accessibilityValue == "Expanded")
        #expect(after.accessibilityActivate())
        #expect(toggled == [next], "Activation acts on what the row shows now, not on its first thread")
    }
}

private extension UIView {
    func firstSubview<T: UIView>(ofType type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let match = subview.firstSubview(ofType: type) { return match }
        }
        return nil
    }
}
