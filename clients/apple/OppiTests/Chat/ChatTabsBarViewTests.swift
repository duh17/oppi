import Testing
import UIKit
@testable import Oppi

/// The bar that draws a chat's tabs and "+": layout at two widths, what VoiceOver
/// hears, and the callbacks a tap, a swipe, Close and the menus fire.
@Suite("Chat tabs bar view")
@MainActor
struct ChatTabsBarViewTests {
    private let style = ChatTabsBarView.Style(
        text: .label,
        dim: .secondaryLabel,
        platter: .tertiarySystemFill,
        lifted: .systemGray5,
        new: .systemPink
    )

    private func item(
        _ key: String,
        _ title: String? = nil,
        image: UIImage? = nil,
        isChat: Bool = false,
        isPreview: Bool = false,
        isNew: Bool = false
    ) -> ChatTabsBarView.Item {
        ChatTabsBarView.Item(
            key: key,
            title: title ?? key.capitalized,
            image: image,
            isChat: isChat,
            isPreview: isPreview,
            isNew: isNew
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

    /// The tab's own picture, not the image of its ×.
    private func picture(in control: UIView) -> UIImageView? {
        control.subviews.compactMap { $0 as? UIImageView }.first
    }

    private func dot(in root: UIView) -> UIView? {
        all(in: root) { view in
            guard view.alpha > 0 else { return false }
            return view.bounds.width == 9 && view.bounds.height == 9
        }.first
    }

    private func textWidth(_ label: UILabel) -> CGFloat {
        ceil(((label.text ?? "") as NSString).size(withAttributes: [.font: label.font as Any]).width)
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
            #expect(view.addButton.frame.size == CGSize(width: 44, height: 44))
            #expect(view.addButton.title(for: .normal)?.hasPrefix("+") == true, "\(width) hides tabs")
            #expect(find("chat.tabs.close", in: view) == nil, "× cuts no name among several, at \(width)")
            let platters = all(in: view) { $0.frame.height == 36 && $0.alpha == 1 && $0.backgroundColor == self.style.platter }
            #expect(platters.count == 1, "one platter sits behind the shown tab at \(width)")
            let shown = try #require(find("chat.tabs.tab.tab5", in: view))
            #expect(platters.first?.frame == shown.frame.insetBy(dx: 4, dy: 4))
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
        #expect(changesLabel.superview?.frame.minX == 14, "a named tab that is not the chat starts its name at 14")
        #expect(changesLabel.convert(changesLabel.bounds, to: changes).maxX == changes.bounds.width - 36, "the × leaves the name 36 before the edge")
        #expect(changesLabel.frame.width >= textWidth(changesLabel), "Changes keeps its whole name")
        #expect(picture(in: changes)?.alpha == 0, "no picture on a named non-chat tab")

        let beta = try #require(find("chat.tabs.tab.beta", in: view))
        let betaLabel = try #require(nameLabel(in: beta))
        #expect(betaLabel.superview?.frame.minX == 14)
        #expect(betaLabel.convert(betaLabel.bounds, to: beta).maxX == beta.bounds.width - 12)
        #expect(betaLabel.frame.width >= textWidth(betaLabel))

        for control in tabControls(in: view) {
            let label = try #require(nameLabel(in: control))
            #expect(label.superview?.alpha == 1, "all tabs fit, so every name shows")
            #expect(label.frame.width >= textWidth(label), "the name of \(control.accessibilityIdentifier ?? "") is cut")
        }

        let chat = try #require(find("chat.title", in: view))
        #expect(picture(in: chat)?.alpha == 1, "the chat keeps its picture")
        let chatLabel = try #require(nameLabel(in: chat))
        #expect(chatLabel.superview?.alpha == 1, "the chat keeps its name")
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
        let window = host(view, width: 244)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        for identifier in ["chat.title", "chat.tabs.tab.b"] {
            let control = try #require(find(identifier, in: view))
            let label = try #require(nameLabel(in: control))
            #expect(label.superview?.alpha == 0)
            #expect(picture(in: control)?.alpha == 1, "an unnamed tab keeps its picture")
        }
        let a = try #require(find("chat.tabs.tab.a", in: view))
        #expect(nameLabel(in: a)?.superview?.alpha == 1)
        #expect(picture(in: a)?.alpha == 0)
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
                item("fresh", "Fresh Tab", isNew: true),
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

        let fresh = try #require(find("chat.tabs.tab.fresh", in: view))
        #expect(fresh.accessibilityLabel == "Fresh Tab")
        #expect(!fresh.accessibilityTraits.contains(.selected))
        #expect(!(nameLabel(in: fresh)?.font.fontDescriptor.symbolicTraits.contains(.traitItalic) ?? true))
        #expect(fresh.accessibilityValue == "New")

        let pictures = all(in: view, where: { ($0 as? UIImageView)?.image === image })
        #expect(pictures.count == 1, "the item's picture is drawn")
        #expect(pictures.first?.frame.width == 30)
        #expect(pictures.first?.frame.height == 30)

        let close = try #require(find("chat.tabs.close", in: view) as? UIButton)
        #expect(close.superview === a, "× moves with its tab")
        #expect(close.frame.maxX == a.bounds.maxX)
        let named = try #require(
            (a.superview?.accessibilityElements as? [UIView])?.first { $0.accessibilityIdentifier == "chat.tabs.close" },
            "a tab hides what is in it, so × is named beside the tabs"
        )
        #expect(named.accessibilityIdentifier == "chat.tabs.close")
        #expect(named.accessibilityLabel == "Close")
        #expect(named.accessibilityTraits.contains(.button))
        #expect(named.isAccessibilityElement)
        #expect(!named.isUserInteractionEnabled, "a tap on it lands on the ×")
        #expect(named.frame == close.convert(close.bounds, to: a.superview))
        #expect(close.frame.width == 44)
        #expect(close.frame.height == 44)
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
        let moreTitle = try #require(narrow.addButton.titleLabel)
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

    @Test func tabsWithoutRoomAreNotDrawnAndPlusCountsThem() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { item("t\($0)", "Tab number \($0) with a longer name") }
        let content = chatContent(items: items, shown: "t2", closes: false)
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

        #expect(view.addButton.accessibilityLabel == "Add a view")
        #expect(view.addButton.accessibilityValue == "5 more open views")
        #expect(view.addButton.title(for: .normal) == "+5")
        #expect(view.addButton.image(for: .normal) == nil)
        #expect(find("chat.tabs.tab.t0", in: view) == nil, "a hidden tab is not a view")
        #expect(find("chat.tabs.tab.t2", in: view) != nil)
        #expect(find("chat.title", in: view) != nil)
    }

    @Test func hiddenNewTabsPutTheNewDotOnPlus() throws {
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

        #expect(!view.addDot.isHidden)
        #expect(view.addDot.backgroundColor == style.new)
        #expect(view.addButton.accessibilityValue == "5 more open views, New")
    }

    @Test func onlyWhatIsNewHasADot() throws {
        let content = chatContent(
            items: [
                item("chat", "Chat", isChat: true),
                item("fresh", "Fresh", isNew: true),
                item("plain", "Plain"),
            ],
            shown: "plain",
            closes: true
        )
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()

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

    /// The name lies over the bar's capsule, so a held tab takes a capsule of its own along and leaves none empty.
    @Test(arguments: ["preview", "tab"])
    func aHeldTabLiftsItsWholeCapsule(held: String) throws {
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        view.apply(chatContent(
            items: [item("chat", "Chat", isChat: true), item("preview", "Preview", isPreview: true), item("tab", "Tab")],
            shown: "preview",
            closes: true
        ), style: style, animated: false)
        window.layoutIfNeeded()
        let tab = try #require(find("chat.tabs.tab.\(held)", in: view))
        let interaction = try #require(tab.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let delegate = try #require(interaction.delegate)
        let configuration = try #require(delegate.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        let platter = try #require(tab.superview?.subviews.first { $0.backgroundColor == style.platter })
        let id = "tab" as NSString
        let lifted = try #require(delegate.contextMenuInteraction?(
            interaction, configuration: configuration, highlightPreviewForItemWithIdentifier: id
        ))
        #expect(lifted.view === tab)
        #expect(lifted.parameters.visiblePath?.bounds == tab.bounds.insetBy(dx: 4, dy: 4))
        #expect(lifted.parameters.backgroundColor == style.lifted)
        #expect(platter.isHidden == (held == "preview"), "no empty capsule where the shown tab was")
        delegate.contextMenuInteraction?(interaction, willEndFor: configuration, animator: nil)
        #expect(!platter.isHidden)
    }

    /// Close in the menu of the shown tab takes the tab away while it is held: the next one shown has its capsule.
    @Test(arguments: [1, 2]) func closingTheHeldTabLeavesTheNextOneMarked(closed: Int) throws {
        let view = ChatTabsBarView()
        let window = host(view, width: 540)
        defer { hideTestWindow(window) }
        let items = [item("chat", "Chat", isChat: true), item("a", "A"), item("b", "B")]
        view.apply(chatContent(items: items, shown: "b"), style: style, animated: false)
        window.layoutIfNeeded()
        let tab = try #require(find("chat.tabs.tab.b", in: view))
        let platter = try #require(tab.superview?.subviews.first { $0.backgroundColor == style.platter })
        let interaction = try #require(tab.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let delegate = try #require(interaction.delegate)
        let configuration = try #require(delegate.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        _ = delegate.contextMenuInteraction?(
            interaction, configuration: configuration, highlightPreviewForItemWithIdentifier: "b" as NSString
        )
        #expect(platter.isHidden)
        // Close, and Close All.
        let left = Array(items.dropLast(closed))
        view.apply(chatContent(items: left, shown: left[left.count - 1].key), style: style, animated: false)
        window.layoutIfNeeded()
        delegate.contextMenuInteraction?(interaction, willEndFor: configuration, animator: nil)
        #expect(!platter.isHidden)
    }

    /// The largest text sizes make a menu's pictures as tall as its words; a tab's picture stays in the bar.
    @Test func everyPictureFitsItsTabAtTheLargestText() throws {
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        for panel in [ChatPanel.files, .git, .outline, .context] {
            var made: UIImage?
            traits.performAsCurrent { made = panel.builtInTabImage(traits: traits) }
            let image = try #require(made)
            #expect(image.size.height <= 32 && image.size.width <= 32, "\(panel): \(image.size)")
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
        #expect(actions.map(\.title) == ["Keep Open", "Close", "Close Others"], "one tab alone has no Close All")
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

    @Test func aDotChangeReusesTheSameControls() throws {
        var items = [item("chat", "Chat", isChat: true)]
        items += (0..<6).map { item("t\($0)", "Tab \($0) with a long name") }
        let view = ChatTabsBarView()
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        view.apply(chatContent(items: items, shown: "t0", closes: false), style: style, animated: false)
        window.layoutIfNeeded()

        let shownBefore = try #require(find("chat.tabs.tab.t0", in: view))
        let chatBefore = try #require(find("chat.title", in: view))

        var changedItems = items
        changedItems[1].isNew = true
        view.apply(chatContent(items: changedItems, shown: "t0", closes: false), style: style, animated: true)
        let shownAfterApply = try #require(find("chat.tabs.tab.t0", in: view))
        #expect(shownBefore === shownAfterApply, "the shown tab control is reused right away")
        window.layoutIfNeeded()

        let shownAfter = try #require(find("chat.tabs.tab.t0", in: view))
        let chatAfter = try #require(find("chat.title", in: view))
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
        #expect(view.addButton.title(for: .normal) == nil, "it counts only what has no room")
        #expect(view.addButton.image(for: .normal) != nil)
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

    // MARK: The motion

    private struct Picture: Equatable {
        var frames: [String: CGRect]
        var named: Set<String>
        var platter: CGRect
        var add: CGRect
    }

    /// What a bar shows once nothing moves any more.
    private func picture(of view: ChatTabsBarView) -> Picture {
        let tabs = tabControls(in: view)
        return Picture(
            frames: Dictionary(uniqueKeysWithValues: tabs.map { ($0.accessibilityIdentifier ?? "", $0.convert($0.bounds, to: view)) }),
            named: Set(tabs.filter { nameLabel(in: $0)?.superview?.alpha == 1 }.compactMap(\.accessibilityIdentifier)),
            platter: all(in: view) { $0.backgroundColor == self.style.platter && $0.alpha == 1 }.first.map { $0.convert($0.bounds, to: view) } ?? .zero,
            add: view.addButton.convert(view.addButton.bounds, to: view)
        )
    }

    /// The row with `count` tabs open; the last one is shown, or the chat.
    private func step(_ count: Int, showsChat: Bool = false) -> ChatTabsBarView.Content {
        let tabs = (0..<count).map { item("t\($0)", "View number \($0)") }
        return chatContent(
            items: [item("chat", "Harvest discount", isChat: true)] + tabs,
            shown: showsChat || count == 0 ? "chat" : "t\(count - 1)",
            closes: count == 1
        )
    }

    private func put(_ count: Int, showsChat: Bool = false, on view: ChatTabsBarView, animated: Bool = true) {
        view.apply(step(count, showsChat: showsChat), style: style, animated: animated)
        view.window?.layoutIfNeeded()
    }

    @Test func quickChangesEndInTheStateOfTheLastOne() async throws {
        for last in [(count: 0, showsChat: true), (count: 1, showsChat: false), (count: 3, showsChat: true), (count: 6, showsChat: false)] {
            let view = ChatTabsBarView()
            view.reducesMotion = { false }
            let window = host(view, width: 268)
            defer { hideTestWindow(window) }
            put(0, on: view)
            for index in 0..<24 {
                put([1, 2, 0, 3, 7, 1, 0, 2][index % 8], showsChat: index % 5 == 0, on: view)
                try await Task.sleep(for: .milliseconds(130))
            }
            put(last.count, showsChat: last.showsChat, on: view)

            let still = ChatTabsBarView()
            let stillWindow = host(still, width: 268)
            defer { hideTestWindow(stillWindow) }
            put(last.count, showsChat: last.showsChat, on: still, animated: false)
            let expected = picture(of: still)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                picture(of: view) == expected
            }, "\(last): \(picture(of: view)) is not \(expected)")
        }
    }

    @Test func anOldNameGoesBeforeTheNewOneComes() throws {
        let view = ChatTabsBarView()
        view.reducesMotion = { false }
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        let items = [item("chat", "Chat", isChat: true), item("a", "Alpha view"), item("b", "Second view")]
        view.apply(chatContent(items: items, shown: "a", closes: false), style: style, animated: false)
        window.layoutIfNeeded()
        view.apply(chatContent(items: items, shown: "b", closes: false), style: style, animated: true)
        window.layoutIfNeeded()

        let old = try nameFade("a", in: view)
        let new = try nameFade("b", in: view)
        let waits = try #require(new.keyTimes?[2].doubleValue)
        #expect(old.duration < new.duration * waits, "the old name is gone when the new one starts")
    }

    @Test func whatIsCaughtOnItsWayStartsFromWhatIsShown() throws {
        let view = ChatTabsBarView()
        view.reducesMotion = { false }
        let window = host(view, width: 200)
        defer { hideTestWindow(window) }
        let items = [item("chat", "Chat", isChat: true), item("a", "Alpha view"), item("b", "Second view")]
        view.apply(chatContent(items: items, shown: "a", closes: false), style: style, animated: false)
        window.layoutIfNeeded()
        // Three changes in one frame: "b" was not on screen yet, "a" still is.
        for key in ["b", "a", "b"] {
            view.apply(chatContent(items: items, shown: key, closes: false), style: style, animated: true)
            window.layoutIfNeeded()
        }
        let old = try #require(try nameFade("a", in: view).values?.first as? CGFloat)
        let new = try #require(try nameFade("b", in: view).values?.first as? CGFloat)
        #expect(old > 0.5, "it goes from where it is")
        #expect(new == 0, "it does not flash up")
    }

    private func nameFade(_ key: String, in view: UIView) throws -> CAKeyframeAnimation {
        let control = try #require(find("chat.tabs.tab.\(key)", in: view))
        let name = try #require(nameLabel(in: control)?.superview)
        return try #require(name.layer.animation(forKey: ChatTabsBarView.fadeKey) as? CAKeyframeAnimation)
    }

    @Test func reduceMotionMovesNothing() throws {
        let view = ChatTabsBarView()
        view.reducesMotion = { true }
        let window = host(view, width: 268)
        defer { hideTestWindow(window) }
        put(0, on: view)
        put(2, on: view)
        let moving = all(in: view) { root in
            (root.layer.animationKeys() ?? []).contains { $0.hasPrefix("position") || $0.hasPrefix("bounds") || $0 == ChatTabsBarView.fadeKey }
        }
        #expect(moving.isEmpty, "only a cross-fade: \(moving)")
        #expect(tabControls(in: view).count == 3)
    }

    @Test func anEqualPassLeavesNothingToDo() throws {
        let view = ChatTabsBarView()
        let window = host(view, width: 268)
        defer { hideTestWindow(window) }
        put(2, on: view, animated: false)
        view.layoutIfNeeded()
        #expect(!view.layer.needsLayout())
        for _ in 0..<3 {
            view.apply(step(2), style: style, animated: true)
            #expect(!view.layer.needsLayout(), "an equal pass asks for no layout")
        }

        // A tab's picture arrives late: drawn, and nothing else.
        var late = step(2)
        late.items[1].image = UIImage(systemName: "sparkles")
        late.items[0].value = "40 percent"
        view.apply(late, style: style, animated: true)
        #expect(!view.layer.needsLayout())
        let tab = try #require(find("chat.tabs.tab.t0", in: view))
        #expect(picture(in: tab)?.image != nil)
        #expect(find("chat.title", in: view)?.accessibilityValue == "40 percent")
    }

    // MARK: "+"

    /// × of the shown tab and "+" are two targets of 44 points, side by side and as far apart as the names allow.
    @Test func closeAndPlusNeverOverlap() throws {
        for (room, name, gap) in [(CGFloat(258), "Changes", CGFloat(8)), (258, "A file with a very long name.swift", 0), (560, "Changes", 8)] {
            let view = ChatTabsBarView()
            let window = host(view, width: room)
            defer { hideTestWindow(window) }
            view.apply(chatContent(items: [item("chat", "Harvest", isChat: true), item("a", name)], shown: "a"), style: style, animated: false)
            window.layoutIfNeeded()
            let tab = try #require(find("chat.tabs.tab.a", in: view))
            let close = try #require(find("chat.tabs.close", in: tab))
            #expect(close.bounds.size == CGSize(width: 44, height: 44))
            let add = view.addButton
            #expect(add.bounds.size == CGSize(width: 44, height: 44))
            let distance = add.convert(add.bounds, to: view).minX - close.convert(close.bounds, to: view).maxX
            #expect(distance == gap, "\(name) in \(room)")
            #expect(add.superview?.bounds.width == add.frame.maxX, "+ ends the pill")
        }
    }

    @Test func plusShowsItsDotAtItsEdgeAndNotOverItsSign() {
        let view = ChatTabsBarView(at: .column)
        let window = host(view, width: 300)
        defer { hideTestWindow(window) }
        view.apply(chatContent(items: [item("a", "Alpha")], shown: "a", showsChat: false), style: style, animated: false)
        window.layoutIfNeeded()
        #expect(view.addButton.accessibilityIdentifier == "chat.tabs.add")
        #expect(view.addDot.isHidden)
        view.newCount = 2
        #expect(!view.addDot.isHidden)
        #expect(view.addButton.accessibilityValue == "2 new")
        #expect(view.addDot.frame.minX > 28 && view.addDot.frame.maxX <= 44)
    }

    /// Something new shows its symbol where "+" is, once, and leaves the dot. With Reduce Motion there is only the dot.
    @Test func anArrivalTakesThePlaceOfPlusForAMoment() async throws {
        let view = ChatTabsBarView()
        let window = host(view, width: 300)
        defer { hideTestWindow(window) }
        view.apply(chatContent(items: [item("chat", "Harvest", isChat: true)], shown: "chat"), style: style, animated: false)
        window.layoutIfNeeded()
        let board = try #require(UIImage(systemName: "rectangle.3.group"))
        view.newCount = 1

        view.reducesMotion = { true }
        view.showArrival(board)
        #expect(!view.isArriving && view.arrivalView.alpha == 0 && !view.addDot.isHidden)

        view.reducesMotion = { false }
        view.showArrival(board)
        #expect(view.isArriving && view.arrivalView.alpha == 1 && view.addButton.tintColor == .clear)
        #expect(!view.addDot.isHidden && view.addButton.accessibilityLabel == "Add a view")
        let map = try #require(UIImage(systemName: "map"))
        view.showArrival(map)
        window.layoutIfNeeded()
        #expect(view.addButton.tintColor == .clear, "a pass in between brings no + back")
        #expect(await waitForMainActorCondition(timeout: .seconds(4)) { !view.isArriving })
        #expect(view.arrivalView.alpha == 0 && view.addButton.tintColor == style.text && !view.addDot.isHidden)
    }

    @Test func aBarWithoutPlusEndsWithItsTabs() throws {
        let view = ChatTabsBarView()
        let window = host(view, width: 300)
        defer { hideTestWindow(window) }
        var content = chatContent(items: [item("chat", "Harvest", isChat: true)], shown: "chat")
        content.adds = false
        view.apply(content, style: style, animated: false)
        window.layoutIfNeeded()
        let chat = try #require(find("chat.title", in: view) as? UIButton)
        #expect(chat.superview?.bounds.width == chat.frame.maxX)
        #expect(view.addButton.alpha == 0)
        #expect(!chat.showsMenuAsPrimaryAction && chat.menu == nil, "the chat's tab opens no menu")
    }

    @Test func closeAllIsInTheMenuOfATabAmongOthers() throws {
        let view = ChatTabsBarView()
        var closedAll = 0
        view.onCloseAll = { closedAll += 1 }
        view.apply(chatContent(items: [item("chat", isChat: true), item("a"), item("b")], shown: "a"), style: style, animated: false)
        let actions = try #require(view.contextMenu(for: item("a"))).children.compactMap { $0 as? UIAction }
        #expect(actions.map(\.title) == ["Close", "Close Others", "Close All"])
        actions.last?.performWithSender(nil, target: nil)
        #expect(closedAll == 1)
    }
}
