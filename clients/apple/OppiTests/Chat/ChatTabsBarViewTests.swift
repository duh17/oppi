import Testing
import UIKit
@testable import Oppi

private final class MenuDelegate: NSObject, UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? { nil }
}

/// The bar that draws a chat's tabs: layout at two widths, what VoiceOver
/// hears, and the callbacks a tap, a swipe, Close and the menus fire.
@Suite("Chat tabs bar view")
@MainActor
struct ChatTabsBarViewTests {
    private let style = ChatTabsBarView.Style(
        text: .label,
        dim: .secondaryLabel,
        platter: .tertiarySystemFill,
        new: .systemPink,
        working: .systemTeal
    )

    private func item(
        _ key: String,
        _ title: String? = nil,
        image: UIImage? = nil,
        isChat: Bool = false,
        isPreview: Bool = false,
        isNew: Bool = false,
        isWorking: Bool = false
    ) -> ChatTabsBarView.Item {
        ChatTabsBarView.Item(
            key: key,
            title: title ?? key.capitalized,
            image: image,
            isChat: isChat,
            isPreview: isPreview,
            isNew: isNew,
            isWorking: isWorking
        )
    }

    private func chatContent(
        items: [ChatTabsBarView.Item],
        shown: String,
        closes: Bool = true,
        showsChat: Bool = true
    ) -> ChatTabsBarView.Content {
        ChatTabsBarView.Content(items: items, shown: shown, closes: closes, showsChat: showsChat)
    }

    private func host(_ view: ChatTabsBarView, width: CGFloat) -> UIWindow {
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: width, height: 220)
        let root = UIViewController()
        root.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: root.view.leadingAnchor),
            view.topAnchor.constraint(equalTo: root.view.topAnchor),
            view.widthAnchor.constraint(equalToConstant: width),
        ])
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func find(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

    private func all(in root: UIView, where matching: (UIView) -> Bool) -> [UIView] {
        var found = matching(root) ? [root] : []
        for subview in root.subviews { found += all(in: subview, where: matching) }
        return found
    }

    private func tabControls(in view: UIView) -> [UIView] {
        all(in: view) { root in
            guard let id = root.accessibilityIdentifier else { return false }
            return id == "chat.title" || id.hasPrefix("chat.tabs.tab.")
        }
    }

    private func nameLabel(in control: UIView) -> UILabel? {
        all(in: control, where: { $0 is UILabel }).first as? UILabel
    }

    private func dot(in root: UIView) -> UIView? {
        all(in: root) { view in
            guard !view.isHidden else { return false }
            return view.bounds.width == 9 && view.bounds.height == 9
        }.first
    }

    private func textWidth(_ label: UILabel) -> CGFloat {
        ceil(((label.text ?? "") as NSString).size(withAttributes: [.font: label.font as Any]).width)
    }

    private func elementTitles(_ elements: [UIMenuElement]) -> [String] {
        elements.flatMap { element -> [String] in
            if let menu = element as? UIMenu {
                return menu.children.flatMap { child in
                    (child as? UIAction)?.title ?? (child as? UIMenu)?.title ?? ""
                }
            }
            return [(element as? UIAction)?.title ?? (element as? UIMenu)?.title ?? ""]
        }
    }

    // MARK: Layout

    @Test func heightConstraintsAndNoIntrinsicWidth() {
        let view = ChatTabsBarView()
        #expect(!view.translatesAutoresizingMaskIntoConstraints)
        #expect(view.accessibilityIdentifier == "chat.tabs")
        #expect(view.intrinsicContentSize.width == UIView.noIntrinsicMetric)
        #expect(view.constraints.contains { constraint in
            constraint.firstAttribute == .width && constraint.constant == 2000 && constraint.priority.rawValue == 240
        })
        #expect(view.constraints.contains { constraint in
            constraint.firstAttribute == .height && constraint.constant == 44 && constraint.priority == .required
        })
    }

    @Test func everyVisibleTabAndMoreIsAtLeastFortyFourHighAndWide() throws {
        var items = [item("chat", "Chat", isChat: true)]
        for index in 0..<11 {
            items.append(item("tab\(index)", "A very long conversation title number \(index)"))
        }
        let content = chatContent(items: items, shown: "tab5", closes: true)

        for width: CGFloat in [200, 540] {
            let view = ChatTabsBarView()
            let window = host(view, width: width)
            defer { hideTestWindow(window) }
            view.apply(content, style: style, animated: false)
            window.layoutIfNeeded()

            let tabs = tabControls(in: view)
            #expect(!tabs.isEmpty)
            for tab in tabs {
                #expect(tab.frame.width >= 44, "a tab at \(width) is \(tab.frame)")
                #expect(tab.frame.height == 44, "a tab at \(width) is \(tab.frame)")
            }
            let more = try #require(find("chat.tabs.more", in: view), "+N appears when tabs are hidden at \(width)")
            #expect(more.frame.width >= 44)
            #expect(more.frame.height == 44)
            let close = try #require(find("chat.tabs.close", in: view), "× appears on the shown tab at \(width)")
            #expect(close.frame.width == 40)
            #expect(close.frame.height == 44)
            let platters = all(in: view) { $0.frame.height == 36 && !$0.isHidden && $0.backgroundColor == self.style.platter }
            #expect(!platters.isEmpty, "a platter sits behind the shown tab at \(width)")
        }
    }

    @Test func namedTabNameFitsItsTextWhenAllFit() throws {
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("changes", "Changes"),
                item("beta", "Beta"),
            ],
            shown: "changes",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let changes = try #require(find("chat.tabs.tab.changes", in: view))
        let changesLabel = try #require(nameLabel(in: changes))
        #expect(changesLabel.frame.minX == 14, "a named tab that is not the chat starts its name at 14")
        #expect(changes.bounds.width - changesLabel.frame.maxX == 38, "the × leaves the name 38 before the edge")
        #expect(changesLabel.frame.width >= textWidth(changesLabel), "Changes keeps its whole name")
        #expect(all(in: changes, where: { $0 is UIImageView }).allSatisfy { $0.isHidden }, "no picture on a named non-chat tab")

        let beta = try #require(find("chat.tabs.tab.beta", in: view))
        let betaLabel = try #require(nameLabel(in: beta))
        #expect(betaLabel.frame.minX == 14)
        #expect(beta.bounds.width - betaLabel.frame.maxX == 12)
        #expect(betaLabel.frame.width >= textWidth(betaLabel))

        for control in tabControls(in: view) {
            let label = try #require(nameLabel(in: control))
            #expect(!label.isHidden, "all tabs fit, so every name shows")
            #expect(label.frame.width >= textWidth(label), "the name of \(control.accessibilityIdentifier ?? "") is cut")
        }

        let chat = try #require(find("chat.title", in: view))
        let chatPicture = try #require(all(in: chat, where: { $0 is UIImageView }).first as? UIImageView)
        #expect(!chatPicture.isHidden, "the chat keeps its picture")
        let chatLabel = try #require(nameLabel(in: chat))
        #expect(!chatLabel.isHidden, "the chat keeps its name")
    }

    @Test func aNewNamedTabPutsItsDotAtTheTopRightCorner() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("fresh", "Fresh", isNew: true)],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let fresh = try #require(find("chat.tabs.tab.fresh", in: view))
        let freshDot = try #require(dot(in: fresh))
        #expect(freshDot.frame.minX > fresh.bounds.midX)
        #expect(freshDot.frame.minY < fresh.bounds.midY)
        #expect(freshDot.frame.minY >= 0 && freshDot.frame.maxX <= fresh.bounds.maxX)
        #expect(freshDot.backgroundColor == style.new)
    }

    @Test func unnamedTabsShowOnlyTheirPicture() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: false
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        for identifier in ["chat.title", "chat.tabs.tab.b"] {
            let control = try #require(find(identifier, in: view))
            let label = try #require(nameLabel(in: control))
            #expect(label.isHidden)
            let picture = try #require(all(in: control, where: { $0 is UIImageView }).first as? UIImageView)
            #expect(!picture.isHidden, "an unnamed tab keeps its picture")
        }
        let a = try #require(find("chat.tabs.tab.a", in: view))
        #expect(nameLabel(in: a)?.isHidden == false)
        #expect(all(in: a, where: { $0 is UIImageView }).allSatisfy { $0.isHidden })
    }

    // MARK: Labels, values, traits and identifiers

    @Test func labelsValuesTraitsAndIdentifiers() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 22, height: 22)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 22, height: 22))
        }
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("a", "Alpha", image: image, isPreview: true),
                item("work", "Working Tab", isWorking: true),
                item("fresh", "Fresh Tab", isNew: true, isWorking: true),
            ],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let chat = try #require(find("chat.title", in: view))
        #expect(chat.accessibilityLabel == "Chat")
        #expect(chat.accessibilityTraits.contains(.button))
        #expect(!chat.accessibilityTraits.contains(.selected))
        #expect(chat.accessibilityValue == nil)
        #expect((chat.accessibilityCustomActions ?? []).isEmpty)

        let a = try #require(find("chat.tabs.tab.a", in: view))
        #expect(a.accessibilityLabel == "Alpha")
        #expect(a.accessibilityTraits.contains(.button))
        #expect(a.accessibilityTraits.contains(.selected))
        #expect((a.accessibilityCustomActions ?? []).map { $0.name } == ["Close"])
        let aLabel = try #require(nameLabel(in: a))
        #expect(aLabel.text == "Alpha")
        #expect(aLabel.font.fontDescriptor.symbolicTraits.contains(.traitItalic), "a preview name is italic")
        #expect(aLabel.lineBreakMode == .byTruncatingTail)

        let work = try #require(find("chat.tabs.tab.work", in: view))
        #expect(work.accessibilityLabel == "Working Tab")
        #expect(work.accessibilityValue == "Working")
        #expect(!work.accessibilityTraits.contains(.selected))
        #expect(!(nameLabel(in: work)?.font.fontDescriptor.symbolicTraits.contains(.traitItalic) ?? true))

        let fresh = try #require(find("chat.tabs.tab.fresh", in: view))
        #expect(fresh.accessibilityValue == "New")

        let pictures = all(in: view, where: { ($0 as? UIImageView)?.image === image })
        #expect(pictures.count == 1, "the item's picture is drawn")
        #expect(pictures.first?.frame.width == 22)
        #expect(pictures.first?.frame.height == 22)

        let close = try #require(find("chat.tabs.close", in: view) as? UIButton)
        #expect(close.superview === view)
        #expect(close.frame.minX >= a.frame.minX && close.frame.maxX <= a.frame.maxX)
        #expect(close.frame.width == 40)
        #expect(close.frame.height == 44)
        #expect(close.accessibilityLabel == "Close")
    }

    @Test func theShownChatHasNoCloseButtonAndIsSelected() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let chat = try #require(find("chat.title", in: view))
        #expect(chat.accessibilityTraits.contains(.selected))
        #expect(find("chat.tabs.close", in: view) == nil, "never × on the chat's tab")
        let a = try #require(find("chat.tabs.tab.a", in: view))
        #expect(!a.accessibilityTraits.contains(.selected))
    }

    @Test func fontsFollowTheTextSizeAndCapAtTheBarLimit() async throws {
        let wideContent = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "a",
            closes: true
        )
        let wide = ChatTabsBarView()
        let wideWindow = host(wide, width: 540)
        defer { hideTestWindow(wideWindow) }
        wide.apply(wideContent, style: style, animated: false)
        wideWindow.layoutIfNeeded()
        let wideTab = try #require(find("chat.tabs.tab.a", in: wide))
        let wideLabel = try #require(nameLabel(in: wideTab))
        let wideFrame = wideLabel.frame.width

        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { index in item("t\(index)", "Tab \(index) with a long name") }
        let narrow = ChatTabsBarView()
        let narrowWindow = host(narrow, width: 200)
        defer { hideTestWindow(narrowWindow) }
        narrow.apply(chatContent(items: items, shown: "t0", closes: false), style: style, animated: false)
        narrowWindow.layoutIfNeeded()
        let more = try #require(find("chat.tabs.more", in: narrow) as? UIButton)
        let moreTitle = try #require(more.titleLabel)
        let narrowTab = try #require(find("chat.tabs.tab.t0", in: narrow))
        let narrowLabel = try #require(nameLabel(in: narrowTab))

        func settle(_ category: UIContentSizeCategory, until done: () -> Bool) async {
            wide.traitOverrides.preferredContentSizeCategory = category
            narrow.traitOverrides.preferredContentSizeCategory = category
            for _ in 0..<150 {
                wide.layoutIfNeeded()
                narrow.layoutIfNeeded()
                if done() { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            try? await Task.sleep(for: .milliseconds(80))
            wide.layoutIfNeeded()
            narrow.layoutIfNeeded()
        }

        await settle(.large) { abs(wideLabel.font.pointSize - 15) < 0.1 }
        let standard = wideLabel.font.pointSize
        #expect(abs(standard - 15) < 0.1, "the name starts at the subheadline size: \(standard)")
        #expect(abs(moreTitle.font.pointSize - standard) < 0.1, "+N follows the same text size")
        #expect(abs(narrowLabel.font.pointSize - standard) < 0.1)

        await settle(.extraExtraExtraLarge) { wideLabel.font.pointSize > standard }
        let capped = wideLabel.font.pointSize
        #expect(capped > standard, "the name grows with the text size")
        #expect(wideLabel.frame.width > wideFrame, "the tab relayouts for the new font")
        #expect(moreTitle.font.pointSize > standard)
        #expect(narrowLabel.font.pointSize > standard)

        await settle(.accessibilityExtraExtraExtraLarge) { wideLabel.font.pointSize > standard }
        #expect(wideLabel.font.pointSize == capped, "the bar caps its text size past the largest standard size")
        #expect(moreTitle.font.pointSize == wideLabel.font.pointSize)
        #expect(narrowLabel.font.pointSize == capped)
    }

    @Test func eachTabHasALargeContentTitleAndViewer() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        for (identifier, title) in [("chat.title", "Chat"), ("chat.tabs.tab.a", "Alpha")] {
            let control = try #require(find(identifier, in: view))
            #expect(control.showsLargeContentViewer)
            #expect(control.largeContentTitle == title)
            #expect(control.interactions.contains { $0 is UILargeContentViewerInteraction })
        }
    }

    @Test func tabsHiddenBehindMoreAreNotDrawnAndMoreCountsThem() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { item("t\($0)", "Tab number \($0) with a longer name") }
        let content = chatContent(items: items, shown: "t2", closes: false)
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let more = try #require(find("chat.tabs.more", in: view))
        #expect(more.accessibilityLabel == "5 more views")
        #expect(more.accessibilityValue == nil)
        #expect(more.accessibilityIdentifier == "chat.tabs.more")
        #expect(find("chat.tabs.tab.t0", in: view) == nil, "a hidden tab is not a view")
        #expect(find("chat.tabs.tab.t2", in: view) != nil)
        #expect(find("chat.title", in: view) != nil)
    }

    @Test func hiddenNewTabsPutTheNewDotOnMore() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { index in
            item("t\(index)", "Tab \(index) with a long name", isNew: index == 5)
        }
        let content = chatContent(items: items, shown: "t0", closes: false)
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let more = try #require(find("chat.tabs.more", in: view))
        let moreDot = try #require(dot(in: more))
        #expect(moreDot.backgroundColor == style.new)
        #expect(more.accessibilityValue == "New")
    }

    @Test func oneHiddenTabSaysOneMoreView() throws {
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("a", "A very long conversation title"),
                item("b", "Beta"),
            ],
            shown: "a",
            closes: false
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 180)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let more = try #require(find("chat.tabs.more", in: view))
        #expect(more.accessibilityLabel == "1 more view")
    }

    @Test func workingAndNewDotsUseStyleWithNewWinning() throws {
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("work", "Work", isWorking: true),
                item("fresh", "Fresh", isNew: true, isWorking: true),
                item("plain", "Plain"),
            ],
            shown: "work",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let work = try #require(find("chat.tabs.tab.work", in: view))
        #expect(try #require(dot(in: work)).backgroundColor == style.working)
        let fresh = try #require(find("chat.tabs.tab.fresh", in: view))
        #expect(try #require(dot(in: fresh)).backgroundColor == style.new)
        let plain = try #require(find("chat.tabs.tab.plain", in: view))
        #expect(dot(in: plain) == nil)
        let chat = try #require(find("chat.title", in: view))
        #expect(dot(in: chat) == nil)
    }

    @Test func showsChatFalseNeitherDrawsNorCountsTheChat() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true,
            showsChat: false
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        #expect(find("chat.title", in: view) == nil)
        #expect(tabControls(in: view).count == 2)
        #expect(find("chat.tabs.tab.a", in: view) != nil)
        #expect(find("chat.tabs.tab.b", in: view) != nil)
    }

    // MARK: Taps, swipes and Close

    @Test func tappingATabCallsOnShowWithItsKey() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        var shown: [String] = []
        view.onShow = { shown.append($0) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let b = try #require(find("chat.tabs.tab.b", in: view) as? UIControl)
        b.sendActions(for: .touchUpInside)
        #expect(shown == ["b"])

        let chat = try #require(find("chat.title", in: view) as? UIControl)
        chat.sendActions(for: .touchUpInside)
        #expect(shown == ["b", "chat"], "a chat tab that is not shown calls onShow")
    }

    @Test func theShownChatTabOpensChatMenuNotOnShow() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        var shown: [String] = []
        view.onShow = { shown.append($0) }
        let menu = UIMenu(children: [UIAction(title: "Chat Info") { _ in }])
        view.chatMenu = menu
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let chat = try #require(find("chat.title", in: view) as? UIButton)
        #expect(chat.showsMenuAsPrimaryAction)
        #expect(chat.menu?.children.compactMap { ($0 as? UIAction)?.title } == ["Chat Info"])
        chat.sendActions(for: .touchUpInside)
        #expect(shown.isEmpty, "tapping the shown chat opens its menu instead")
    }

    @Test func theCloseButtonCallsOnCloseWithTheShownKey() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        var closed: [String] = []
        view.onClose = { closed.append($0) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let close = try #require(find("chat.tabs.close", in: view) as? UIButton)
        close.sendActions(for: .touchUpInside)
        #expect(closed == ["a"])
    }

    @Test func theVoiceOverCloseActionCallsOnCloseWithItsOwnKey() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        var closed: [String] = []
        view.onClose = { closed.append($0) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let b = try #require(find("chat.tabs.tab.b", in: view))
        let action = try #require(b.accessibilityCustomActions?.first { $0.name == "Close" })
        #expect(action.actionHandler?(action) == true)
        #expect(closed == ["b"])
    }

    @Test func swipesWalkTheRowAndStopAtBothEnds() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        var shown: [String] = []
        view.onShow = { shown.append($0) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let directions = (view.gestureRecognizers ?? []).compactMap { ($0 as? UISwipeGestureRecognizer)?.direction }
        #expect(directions.contains(.left))
        #expect(directions.contains(.right))

        let swiper = UISwipeGestureRecognizer()
        swiper.direction = .right
        view.handleSwipe(swiper)
        #expect(shown.isEmpty, "at the first stop a right swipe stays put")

        swiper.direction = .left
        view.handleSwipe(swiper)
        #expect(shown == ["a"], "a left swipe goes to the next tab")

        // Put the last tab on screen and walk back.
        view.apply(chatContent(items: content.items, shown: "b", closes: true), style: style, animated: false)
        window.layoutIfNeeded()
        shown.removeAll()
        swiper.direction = .left
        view.handleSwipe(swiper)
        #expect(shown.isEmpty, "at the last stop a left swipe stays put")
        swiper.direction = .right
        view.handleSwipe(swiper)
        #expect(shown == ["a"], "a right swipe goes to the previous tab")
    }

    // MARK: Menus and state

    @Test func holdingATabOffersKeepCloseAndCloseOthersButNothingOnChat() throws {
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("preview", "Preview", isPreview: true),
                item("tab", "Tab"),
            ],
            shown: "preview",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let chat = try #require(find("chat.title", in: view))
        #expect(chat.interactions.compactMap { $0 as? UIContextMenuInteraction }.isEmpty, "nothing on the chat's tab")

        let preview = try #require(find("chat.tabs.tab.preview", in: view))
        let previewInteraction = try #require(preview.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        _ = try #require(
            previewInteraction.delegate?.contextMenuInteraction(previewInteraction, configurationForMenuAtLocation: .zero)
        )
        let tab = try #require(find("chat.tabs.tab.tab", in: view))
        let tabInteraction = try #require(tab.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        #expect(
            tabInteraction.delegate?.contextMenuInteraction(tabInteraction, configurationForMenuAtLocation: .zero) != nil
        )
    }

    @Test func moreIsAButtonWithADeferredMenu() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { item("t\($0)", "Tab \($0) with a long name") }
        let content = chatContent(items: items, shown: "t0", closes: false)
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let more = try #require(find("chat.tabs.more", in: view) as? UIButton)
        #expect(more.showsMenuAsPrimaryAction)
        #expect(more.menu?.children.first is UIDeferredMenuElement)
        #expect(more.title(for: .normal) == "+5")
        #expect(more.image(for: .normal) == nil, "+N carries no dots before it")
    }

    @Test func theChatTabsContextMenuConfigurationIsNotNil() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.chatMenu = UIMenu(children: [UIAction(title: "Chat Info") { _ in }])
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let chat = try #require(find("chat.title", in: view) as? UIButton)
        let interaction = UIContextMenuInteraction(delegate: MenuDelegate())
        let configuration = chat.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero)
        #expect(configuration != nil, "the shown chat tab has a menu, so its configuration is not nil")
    }

    @Test func overflowMenuEntriesAndCallbacks() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        var shown: [String] = []
        var closed: [String] = []
        var closedOthers: [String] = []
        var closedAll = 0
        view.onShow = { shown.append($0) }
        view.onClose = { closed.append($0) }
        view.onCloseOthers = { closedOthers.append($0) }
        view.onCloseAll = { closedAll += 1 }
        view.apply(content, style: style, animated: false)

        let elements = view.overflowMenuElements()
        let tabActions = elements.prefix(3).compactMap { $0 as? UIAction }
        #expect(tabActions.map(\.title) == ["Chat", "Alpha", "Beta"])
        #expect(tabActions.map(\.state) == [.off, .on, .off])
        let closeMenu = try #require(elements.last as? UIMenu)
        let commands = closeMenu.children.compactMap { $0 as? UIAction }
        #expect(commands.map(\.title) == ["Close", "Close Others", "Close All"])

        tabActions[2].performWithSender(nil, target: nil)
        #expect(shown == ["b"])
        commands[0].performWithSender(nil, target: nil)
        #expect(closed == ["a"])
        commands[1].performWithSender(nil, target: nil)
        #expect(closedOthers == ["a"])
        commands[2].performWithSender(nil, target: nil)
        #expect(closedAll == 1)
    }

    @Test func overflowMenuHasNoCloseCommandsForTheChat() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha")],
            shown: "chat",
            closes: true
        )
        let view = ChatTabsBarView()
        view.apply(content, style: style, animated: false)

        let elements = view.overflowMenuElements()
        #expect(elements.count == 2)
        #expect(elements.allSatisfy { $0 is UIAction })
        let actions = elements.compactMap { $0 as? UIAction }
        #expect(actions.map(\.title) == ["Chat", "Alpha"])
        #expect(actions.map(\.state) == [.on, .off])
        let titles = elementTitles(elements)
        for command in ["Close", "Close Others", "Close All"] {
            #expect(!titles.contains(command), "\(command) is absent while the chat is shown")
        }
    }

    @Test func contextMenuEntriesAndCallbacks() throws {
        let view = ChatTabsBarView()
        var kept: [String] = []
        var closed: [String] = []
        var closedOthers: [String] = []
        view.onKeep = { kept.append($0) }
        view.onClose = { closed.append($0) }
        view.onCloseOthers = { closedOthers.append($0) }

        let preview = item("preview", "Preview", isPreview: true)
        let menu = try #require(view.contextMenu(for: preview))
        let actions = menu.children.compactMap { $0 as? UIAction }
        #expect(actions.map(\.title) == ["Keep Open", "Close", "Close Others"])
        actions[0].performWithSender(nil, target: nil)
        #expect(kept == ["preview"])
        actions[1].performWithSender(nil, target: nil)
        #expect(closed == ["preview"])
        actions[2].performWithSender(nil, target: nil)
        #expect(closedOthers == ["preview"])

        let plain = item("tab", "Tab")
        let plainMenu = try #require(view.contextMenu(for: plain))
        #expect(plainMenu.children.compactMap { ($0 as? UIAction)?.title } == ["Close", "Close Others"])
        #expect(view.contextMenu(for: item("chat", "Chat", isChat: true)) == nil)
    }

    @Test func aDotChangeReusesTheSameControlsAndMoreButton() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { item("t\($0)", "Tab \($0) with a long name") }
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(chatContent(items: items, shown: "t0", closes: false), style: style, animated: false)
        window.layoutIfNeeded()

        let moreBefore = try #require(find("chat.tabs.more", in: view))
        let shownBefore = try #require(find("chat.tabs.tab.t0", in: view))
        let chatBefore = try #require(find("chat.title", in: view))

        var changedItems = items
        changedItems[1].isWorking = true
        view.apply(chatContent(items: changedItems, shown: "t0", closes: false), style: style, animated: true)
        #expect(moreBefore.superview === view, "+N is not detached while something is still hidden")
        let shownAfterApply = try #require(find("chat.tabs.tab.t0", in: view))
        #expect(shownBefore === shownAfterApply, "the shown tab control is reused right away")
        window.layoutIfNeeded()

        let moreAfter = try #require(find("chat.tabs.more", in: view))
        let shownAfter = try #require(find("chat.tabs.tab.t0", in: view))
        let chatAfter = try #require(find("chat.title", in: view))
        #expect(moreBefore === moreAfter, "+N stays when tabs are still hidden")
        #expect(shownBefore === shownAfter, "the shown tab control is reused")
        #expect(chatBefore === chatAfter, "the chat control is reused")
        #expect(dot(in: shownAfter) != nil)

        let plain = chatContent(
            items: [item("chat", "Chat", isChat: true), item("t0", "Tab 0")],
            shown: "t0",
            closes: false
        )
        view.apply(plain, style: style, animated: false)
        window.layoutIfNeeded()
        #expect(find("chat.tabs.more", in: view) == nil, "+N leaves only when nothing is hidden")
    }

    @Test func equalContentAppliesNothing() throws {
        let content = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        let before = tabControls(in: view).map(ObjectIdentifier.init)
        let framesBefore = tabControls(in: view).map(\.frame)
        view.apply(content, style: style, animated: true)
        window.layoutIfNeeded()
        let after = tabControls(in: view).map(ObjectIdentifier.init)
        #expect(before == after, "equal content keeps the very same controls, so an open menu stays")
        #expect(tabControls(in: view).map(\.frame) == framesBefore)

        // A real change does apply.
        let changed = chatContent(
            items: [item("chat", "Chat", isChat: true), item("a", "Alpha Renamed"), item("b", "Beta")],
            shown: "a",
            closes: true
        )
        view.apply(changed, style: style, animated: false)
        window.layoutIfNeeded()
        let a = try #require(find("chat.tabs.tab.a", in: view))
        #expect(nameLabel(in: a)?.text == "Alpha Renamed")
    }
}
