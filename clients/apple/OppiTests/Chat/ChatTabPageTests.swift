import Testing
import UIKit
@testable import Oppi

/// A page in a chat's tab: no bar, its buttons as menu rows, one step back at a time, and nothing said behind a lock.
@Suite("Chat tab page")
@MainActor
struct ChatTabPageTests {
    private final class Form: UIViewController, EditsInTab {
        var isEditingInTab = false { didSet { chatTab?.pageMayHaveChanged() } }
    }

    private func tab(_ root: UIViewController, chat: Bool = true) -> RouterNavigationController {
        let stack = RouterNavigationController(rootViewController: root)
        stack.isChatTab = chat
        stack.loadViewIfNeeded()
        stack.pageMayHaveChanged()
        return stack
    }

    private func item(_ title: String, _ run: @escaping () -> Void = {}) -> UIBarButtonItem {
        UIBarButtonItem(title: title, primaryAction: UIAction(title: title) { _ in run() })
    }

    @Test func aPageBeingEditedHandsItsDoneToTheChatsBarAndTheRestToTheMenu() {
        let form = Form()
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in })
        let status = UIView()
        status.accessibilityLabel = "Edited"
        form.navigationItem.leftBarButtonItem = LeaveBarButtonItem(systemItem: .cancel)
        form.navigationItem.rightBarButtonItems = [done, item("Preview"), UIBarButtonItem(customView: status)]
        let stack = tab(form)
        #expect(stack.isNavigationBarHidden && stack.page.done == nil)
        var changes = 0
        stack.onPageChange = { changes += 1 }
        form.isEditingInTab = true
        #expect(stack.isNavigationBarHidden, "the chat's bar is the only one")
        #expect(stack.page.isEdited && stack.page.done === done && changes == 1)
        #expect(stack.page.rows.compactMap { ($0 as? UIAction)?.title } == ["Edited", "Preview"], "its way out is the chat's Back")
        done.isEnabled = false
        stack.pageMayHaveChanged()
        #expect(changes == 2, "the chat's button follows")
        form.isEditingInTab = false
        #expect(stack.isNavigationBarHidden && stack.page.done == nil)
        #expect(!tab(Form(), chat: false).isNavigationBarHidden, "elsewhere a page keeps its bar")
    }

    @Test func theShareReviewHandsOverItsShareAndItsCancelIsTheChatsBack() {
        let review = ShareSessionRedactionViewController(
            review: ShareSessionRedactionReview(), isSharing: { false }, onRefresh: {}, onShare: {}, onCancel: {}
        )
        review.updateProperties()
        let stack = tab(review)
        #expect(stack.isNavigationBarHidden)
        #expect(stack.page.done?.title == "Share" && stack.page.rows.isEmpty)
    }

    @Test func aReadersOwnStackInsideThePageLosesItsBarToo() {
        let page = UIViewController()
        let reader = UIViewController()
        reader.navigationItem.leftBarButtonItem = LeaveBarButtonItem(title: "Back")
        reader.navigationItem.rightBarButtonItem = item("Copy")
        let inner = UINavigationController(rootViewController: reader)
        page.addChild(inner)
        inner.didMove(toParent: page)
        let stack = tab(page)
        #expect(inner.isNavigationBarHidden)
        #expect(stack.page.rows.compactMap { ($0 as? UIAction)?.title } == ["Copy"], "its way out is the chat's Back")
    }

    @Test func rowsKeepOrderMenusActionsAndStates() throws {
        let screen = UIViewController()
        var ran = 0
        let off = item("Forward")
        off.isEnabled = false
        let sort = UIBarButtonItem(title: "Sort", menu: UIMenu(children: [UIAction(title: "Name") { _ in }]))
        let hidden = item("Hidden")
        hidden.isHidden = true
        let more = UIBarButtonItem(title: "More", image: .icon(.actionMore), menu: UIMenu(children: [UIAction(title: "Pin") { _ in }]))
        // Rightmost first, as a bar takes them.
        screen.navigationItem.rightBarButtonItems = [more, hidden, sort, off, item("Share") { ran += 1 }]
        screen.navigationItem.additionalOverflowItems = UIDeferredMenuElement.uncached { $0([]) }
        let rows = tab(screen).page.rows
        #expect(rows.compactMap { ($0 as? UIAction)?.title ?? ($0 as? UIMenu)?.title } == ["Share", "Forward", "Sort", "Pin"])
        #expect(rows.last is UIDeferredMenuElement, "the page's own … comes last")
        #expect((rows[1] as? UIAction)?.attributes == .disabled)
        #expect((rows[2] as? UIMenu)?.children.map(\.title) == ["Name"])
        (rows[0] as? UIAction)?.performWithSender(nil, target: nil)
        #expect(ran == 1)
    }

    @Test func aSystemItemsEmptyPrimaryActionTitleTakesItsName() throws {
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in })
        done.accessibilityLabel = "Save"
        #expect(done.primaryAction?.title == "", "UIKit gives a system item's primary action an empty title")
        let row = try #require(done.menuRow() as? UIAction)
        #expect(row.title == "Save")
    }

    @Test func aPlaceWithAnEmptyActionTitleIsNamedBack() {
        let root = UIViewController()
        root.title = "Files"
        let stack = tab(root)
        let web = UIViewController()
        web.title = "Guide"
        stack.pushViewController(web, animated: false)
        web.navigationItem.backAction = UIAction(title: "") { _ in }
        #expect(stack.page.stepLabel == "Back")
    }

    @Test func aViewThatIsNoControlHasNoRowAndAButtonHasOne() throws {
        #expect(UIBarButtonItem(customView: UILabel()).menuRow() == nil)
        var ran = 0
        let button = UIButton(primaryAction: UIAction(title: "Run") { _ in ran += 1 })
        button.accessibilityLabel = "Run"
        let row = try #require(UIBarButtonItem(customView: button).menuRow() as? UIAction)
        #expect(row.title == "Run")
        row.performWithSender(nil, target: nil)
        #expect(ran == 1)
    }

    @Test func aStepIsThePagesOwnPlaceBeforeThePageBelow() {
        let root = UIViewController()
        root.title = "Files"
        let stack = tab(root)
        #expect(stack.page.step == nil && stack.page.deeperName == nil)
        let web = UIViewController()
        web.title = "Guide"
        stack.pushViewController(web, animated: false)
        #expect(stack.page.deeperName == "Guide")
        #expect(stack.page.stepLabel == "Back to Files")
        web.navigationItem.backAction = UIAction(title: "Start") { _ in }
        guard case .place? = stack.page.step else { return #expect(Bool(false), "the page's own place goes first") }
        #expect(stack.page.stepLabel == "Back to Start")
    }

    @Test func behindALockThePageSaysNothing() {
        let page = UIViewController()
        page.title = "Secret plan"
        page.navigationItem.rightBarButtonItem = item("Copy")
        let root = UIViewController()
        let stack = tab(root)
        stack.pushViewController(page, animated: false)
        var changes = 0
        stack.onPageChange = { changes += 1 }
        let cover = ScopedLockCoverViewController(title: "Reader", closeTitle: "Close", onClose: {})
        page.addChild(cover)
        cover.didMove(toParent: page)
        #expect(stack.page.deeperName == nil && stack.page.rows.isEmpty && !stack.page.hasRows)
        #expect(changes == 1, "the cover says so itself")
    }

    @Test func samePageSaysNothingTwice() {
        let root = UIViewController()
        let stack = tab(root)
        var changes = 0
        stack.onPageChange = { changes += 1 }
        for _ in 0..<5 { stack.pageMayHaveChanged() }
        #expect(changes == 0)
        root.title = "Later"
        #expect(changes == 1, "a title is watched")
    }
}

@Suite("Files tab's folder history")
struct FolderHistoryTests {
    @Test func backReturnsToWhereATapOnThePathWasMade() {
        var history = FolderHistory()
        for path in ["src/", "src/ui/", ""] { history.visit(path) }
        history.goBack()
        #expect(history.current == "src/ui/")
        #expect(history.forward == [""])
        history.goBack()
        history.goBack()
        #expect(history.current.isEmpty && history.back.isEmpty)
        history.goBack()
        #expect(history.current.isEmpty, "nothing before the first")
    }

    @Test func openingTheFolderAheadKeepsTheWayAndAnotherStartsANewOne() {
        var history = FolderHistory()
        for path in ["a/", "a/b/", "a/b/c/"] { history.visit(path) }
        history.goBack()
        history.goBack()
        history.visit("a/b/")
        #expect(history.forward == ["a/b/c/"])
        history.goBack()
        history.visit("d/")
        #expect(history.forward.isEmpty)
        #expect(history.back == ["", "a/"])
    }
}
