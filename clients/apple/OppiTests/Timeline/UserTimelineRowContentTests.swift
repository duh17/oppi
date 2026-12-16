import SwiftUI
import Testing
import UIKit

@testable import Oppi

@Suite("UserTimelineRowContent")
struct UserTimelineRowContentTests {
    @MainActor
    @Test("answered-question footer stays on one line across expand, collapse, and narrow cell reuse")
    func askAnswerRecapFooterStaysSingleLineAcrossExpandCollapseAndReuse() throws {
        let pair = AskAnswerPair(
            question: "Settings: On-device and Server dictation models for build 63?",
            answer: "Apple and Cohere Nano now; add Compact when it passes (recommended)"
        )
        let expandedText = """
        **Q:** Settings: On-device and Server dictation models for build 63?
        ◉ **Apple and Cohere Nano now; add Compact when it passes (recommended)** — Ship proven models first
        ○ Ship Apple, Nano, and Compact together — Include Compact before full QA
        """
        func makeRecapConfig(
            text: String = expandedText,
            pairs: [AskAnswerPair] = [pair],
            isExpanded: Bool
        ) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: text,
                images: [],
                canFork: false,
                onFork: nil,
                itemID: "ask-answer-ask-1",
                chromeStyle: .conversation,
                askRecap: AskAnswerRecap(pairs: pairs, isExpanded: isExpanded)
            )
        }
        func footerLabel(in root: UIView) throws -> UILabel {
            let toggle = try #require(
                firstSubview(
                    withAccessibilityIdentifier: "chat.timeline.user.ask-answer-ask-1.ask-recap.toggle",
                    in: root
                )
            )
            return try #require(firstSubview(ofType: UILabel.self, in: toggle))
        }
        func singleLineHeight(for label: UILabel) -> CGFloat {
            ceil(label.font.lineHeight)
        }
        let width: CGFloat = 393
        func layOut(_ view: UIView) {
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .defaultLow
            )
            view.frame = CGRect(x: 0, y: 0, width: width, height: fitted.height)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 852))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        // 1. Expand → collapse, then recycle the view through a 1-char user bubble ("y")
        // and back to the collapsed ask recap (same footer text).
        let view = UserTimelineRowContentView(configuration: makeRecapConfig(isExpanded: false))
        host.view.addSubview(view)
        // A pre-sizing layout pass at zero bounds (as during cell install/prefetch) must not
        // latch the footer label to a tiny width.
        view.layoutIfNeeded()
        layOut(view)

        let afterZero = try footerLabel(in: view)
        let lineHeight = singleLineHeight(for: afterZero)
        #expect(
            afterZero.bounds.width >= 150,
            "Footer label collapsed to \(afterZero.bounds.width)pt after initial zero-bounds layout"
        )
        #expect(
            afterZero.bounds.height <= lineHeight * 2.2,
            "Footer label wrapped vertically (\(afterZero.bounds.height)pt vs lineHeight \(lineHeight)pt)"
        )

        // Toggle expand → collapse on the real view.
        view.configuration = makeRecapConfig(isExpanded: true)
        layOut(view)
        let expandedLabel = try footerLabel(in: view)
        #expect(expandedLabel.bounds.width >= 80)
        #expect(expandedLabel.bounds.height <= lineHeight * 2.2)

        view.configuration = makeRecapConfig(isExpanded: false)
        layOut(view)
        let collapsedLabel = try footerLabel(in: view)
        #expect(
            collapsedLabel.bounds.width >= 150,
            "Footer label collapsed to \(collapsedLabel.bounds.width)pt after expand → collapse"
        )
        #expect(
            collapsedLabel.bounds.height <= lineHeight * 2.2,
            "Footer label wrapped to \(collapsedLabel.bounds.height)pt after expand → collapse"
        )

        // Reuse the view for a narrow user message ("y"), then back for the collapsed ask recap.
        view.configuration = UserTimelineRowConfiguration(
            text: "y",
            images: [],
            canFork: false,
            onFork: nil,
            itemID: "user-short",
            chromeStyle: .conversation
        )
        layOut(view)

        view.configuration = makeRecapConfig(isExpanded: false)
        layOut(view)
        let reusedLabel = try footerLabel(in: view)
        #expect(
            reusedLabel.bounds.width >= 150,
            "Footer label stayed narrow (\(reusedLabel.bounds.width)pt) after reuse through a short user bubble"
        )
        #expect(
            reusedLabel.bounds.height <= lineHeight * 2.2,
            "Footer label wrapped vertically (\(reusedLabel.bounds.height)pt) after reuse through a short user bubble"
        )

        // 2. Short expanded ask text must not shrink the bubble narrower than "Hide question".
        let shortPair = AskAnswerPair(question: "OK?", answer: "Yes")
        let shortExpanded = "**Q:** OK?\n◉ **Yes**"
        view.configuration = makeRecapConfig(text: shortExpanded, pairs: [shortPair], isExpanded: false)
        layOut(view)
        view.configuration = makeRecapConfig(text: shortExpanded, pairs: [shortPair], isExpanded: true)
        layOut(view)
        let shortExpandedLabel = try footerLabel(in: view)
        #expect(
            shortExpandedLabel.bounds.width >= 90,
            "Short expanded ask shrank footer label to \(shortExpandedLabel.bounds.width)pt"
        )
        #expect(
            shortExpandedLabel.bounds.height <= lineHeight * 2.2,
            "Short expanded ask wrapped footer label to \(shortExpandedLabel.bounds.height)pt"
        )
        view.configuration = makeRecapConfig(text: shortExpanded, pairs: [shortPair], isExpanded: false)
        layOut(view)
        let shortCollapsedLabel = try footerLabel(in: view)
        #expect(shortCollapsedLabel.bounds.width >= 150)
        #expect(shortCollapsedLabel.bounds.height <= lineHeight * 2.2)
    }

    @MainActor
    @Test("fullscreen image viewer pins image to content-layout edges")
    func fullscreenViewerPinsImageToContentEdges() throws {
        let viewController = FullScreenImageViewController(image: makeTestImage())
        viewController.loadViewIfNeeded()
        viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewController.view.setNeedsLayout()
        viewController.view.layoutIfNeeded()

        let scrollView = try #require(firstSubview(ofType: UIScrollView.self, in: viewController.view))
        let imageView = try #require(firstSubview(ofType: UIImageView.self, in: scrollView))

        let allConstraints = scrollView.constraints + viewController.view.constraints

        #expect(
            hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .leading,
                and: scrollView.contentLayoutGuide,
                attribute: .leading
            )
        )
        #expect(
            hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .trailing,
                and: scrollView.contentLayoutGuide,
                attribute: .trailing
            )
        )
        #expect(
            hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .top,
                and: scrollView.contentLayoutGuide,
                attribute: .top
            )
        )
        #expect(
            hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .bottom,
                and: scrollView.contentLayoutGuide,
                attribute: .bottom
            )
        )

        // Guard against previous regression pattern.
        #expect(
            !hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .centerX,
                and: scrollView.contentLayoutGuide,
                attribute: .centerX
            )
        )
        #expect(
            !hasConstraint(
                in: allConstraints,
                between: imageView,
                attribute: .centerY,
                and: scrollView.contentLayoutGuide,
                attribute: .centerY
            )
        )
    }

    @MainActor
    @Test("fullscreen image viewer starts with viewport-sized content at zoom 1")
    func fullscreenViewerInitialLayoutMatchesViewport() throws {
        let viewController = FullScreenImageViewController(image: makeTestImage())
        viewController.loadViewIfNeeded()
        viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewController.view.setNeedsLayout()
        viewController.view.layoutIfNeeded()

        let scrollView = try #require(firstSubview(ofType: UIScrollView.self, in: viewController.view))
        let imageView = try #require(firstSubview(ofType: UIImageView.self, in: scrollView))

        let tolerance: CGFloat = 0.5

        #expect(abs(imageView.frame.minX) <= tolerance)
        #expect(abs(imageView.frame.minY) <= tolerance)
        #expect(abs(imageView.frame.width - scrollView.bounds.width) <= tolerance)
        #expect(abs(imageView.frame.height - scrollView.bounds.height) <= tolerance)

        #expect(abs(scrollView.contentSize.width - scrollView.bounds.width) <= tolerance)
        #expect(abs(scrollView.contentSize.height - scrollView.bounds.height) <= tolerance)
    }

    @MainActor
    @Test("fullscreen image viewer uses theme navigation chrome")
    func fullscreenViewerUsesThemeNavigationChrome() throws {
        let palette = ThemeRuntimeState.currentThemeID().palette
        let viewController = FullScreenImageViewController(image: makeTestImage())
        let navigation = UINavigationController(rootViewController: viewController)

        navigation.loadViewIfNeeded()
        viewController.loadViewIfNeeded()

        let doneButton = try #require(viewController.navigationItem.leftBarButtonItem)
        #expect(doneButton.accessibilityLabel == "Done")
        #expect(doneButton.accessibilityIdentifier == "fullscreen-image.dismiss")
        #expect(color(doneButton.tintColor, approximatelyEquals: palette.cyan))

        // Nav bar has no custom appearance — iOS 26 Liquid Glass handles chrome
        let navAppearance = navigation.navigationBar.standardAppearance
        #expect(navAppearance.backgroundColor == nil, "Liquid Glass nav bar should not set explicit backgroundColor")

        let rightItems = viewController.navigationItem.rightBarButtonItems ?? []
        #expect(rightItems.contains { $0.accessibilityLabel == "Share" })
        #expect(rightItems.contains { $0.accessibilityLabel == "Save" })
        #expect(firstSubview(ofType: UIToolbar.self, in: viewController.view) == nil)
    }

    @MainActor
    @Test("fullscreen image theme notification updates navigation controller chrome")
    func fullscreenImageThemeNotificationUpdatesNavigationController() throws {
        let originalThemeID = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalThemeID) }

        ThemeRuntimeState.setThemeID(.dark)
        let navigation = try #require(
            FullScreenImageViewController.makeSlideDownController(image: makeTestImage())
                as? UINavigationController
        )
        navigation.loadViewIfNeeded()
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageViewController)
        viewer.loadViewIfNeeded()
        #expect(navigation.overrideUserInterfaceStyle == .dark)

        ThemeRuntimeState.setThemeID(.light)
        NotificationCenter.default.post(name: .oppiThemeDidChange, object: nil)

        #expect(navigation.overrideUserInterfaceStyle == .light)
        #expect(color(navigation.view.backgroundColor, approximatelyEquals: ThemePalettes.light.bgDark))
    }

    @MainActor
    @Test("tool timeline image presentation uses page-sheet swipe dismiss")
    func toolTimelineImagePresentationUsesPageSheet() throws {
        let window = UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.loadViewIfNeeded()

        let source = UIView(frame: .zero)
        host.view.addSubview(source)

        ToolTimelineRowPresentationHelpers.presentFullScreenImage(makeTestImage(), from: source)

        let navigation = try #require(host.presentedViewController as? UINavigationController)
        #expect(navigation.modalPresentationStyle == .pageSheet)
        #expect(navigation.viewControllers.first is FullScreenImageViewController)

        let sheet = try #require(navigation.sheetPresentationController)
        #expect(sheet.prefersGrabberVisible)
        #expect(sheet.detents.count == 1)

        host.dismiss(animated: false)
        window.isHidden = true
    }

    @MainActor
    @Test("user row truncates oversized text for display")
    func userRowTruncatesOversizedTextForDisplay() throws {
        let longText = String(repeating: "0123456789abcdef", count: 1_000)
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: longText,
                images: [],
                canFork: false,
                onFork: nil,
            )
        )

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let renderedTextView = try #require(userMessageTextView(in: view))
        let renderedText = try #require(renderedTextView.text)

        #expect(renderedText.contains("message truncated for display"))
        #expect(renderedText.count < longText.count)
    }

    @MainActor
    @Test("re-applying an unchanged agent report keeps its table; new text replaces it")
    func reapplyingUnchangedAgentReportKeepsItsTable() throws {
        // UIKit re-applies an unchanged configuration during layout passes. Rebuilding the
        // table each time froze scrolling for seconds on a long subagent report.
        let report = """
        **Verdict: APPROVE.**

        | Finding | Status |
        |---|---|
        | P2-1 summary goes stale after an edit on the pushed page | Fixed. The page observes the change notification. |
        | P3-1 menu rebuilt on every pass | Fixed. |
        """
        let origin = MessageOrigin(kind: "session", sessionId: "child", name: "Review", intent: "report")
        // Opened: the report's table is the row's own Markdown body.
        func configuration(_ text: String) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: text,
                images: [],
                canFork: false,
                onFork: nil,
                agentMessage: AgentMessageCard(
                    origin: origin,
                    preview: AgentMessageCard.preview(forMarkdown: text).text,
                    isExpanded: true,
                    canExpand: true
                )
            )
        }
        let view = UserTimelineRowContentView(configuration: configuration(report))
        let table = try #require(firstSubview(ofType: NativeTableBlockView.self, in: view))

        view.configuration = configuration(report)
        #expect(firstSubview(ofType: NativeTableBlockView.self, in: view) === table)

        view.configuration = configuration(report + "\n\nFollow-up line.")
        let replaced = try #require(firstSubview(ofType: NativeTableBlockView.self, in: view))
        #expect(replaced !== table)
        #expect(table.superview == nil)
    }

    /// The agent card's header is the fold control assistive tech drives, the
    /// sender's session is its custom action, and a cell reused for a plain user
    /// message keeps none of it.
    @MainActor
    @Test("agent card header folds on activation and leaves nothing behind on reuse")
    func agentCardHeaderFoldsOnActivationAndResetsOnReuse() throws {
        let origin = MessageOrigin(kind: "session", sessionId: "child", name: "Review", intent: "report")
        var toggles = 0
        var opens = 0
        let report = "## Verdict\n\nThe change is ready.\n\n| Finding | Status |\n|---|---|\n| P2-1 | Fixed |"

        func card(canExpand: Bool) -> AgentMessageCard {
            var card = AgentMessageCard(
                origin: origin,
                preview: AgentMessageCard.preview(forMarkdown: report).text,
                isExpanded: false,
                canExpand: canExpand
            )
            card.onToggleExpand = { toggles += 1 }
            card.onOpenSender = { opens += 1 }
            return card
        }

        func configuration(card: AgentMessageCard?) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: report,
                images: [],
                canFork: false,
                onFork: nil,
                itemID: "agent-1",
                agentMessage: card
            )
        }

        let view = UserTimelineRowContentView(configuration: configuration(card: card(canExpand: true)))
        let header = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.agent-message.agent-1.header", in: view)
        )
        #expect(header.accessibilityLabel == "Report from Review")
        #expect(header.accessibilityValue == "Collapsed")
        #expect(header.accessibilityTraits.contains(.button))
        let openAction = try #require(header.accessibilityCustomActions?.first)
        #expect(openAction.name == "Open Review")
        #expect(header.accessibilityActivate())
        #expect(toggles == 1)
        _ = openAction.target?.perform(openAction.selector)
        #expect(opens == 1)
        // The sender's name is a touch target, not a second element over the header.
        let sender = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.agent-message.agent-1.open-sender", in: view)
        )
        #expect(!sender.isAccessibilityElement)
        #expect(firstSubview(
            withAccessibilityIdentifier: "chat.agent-message.agent-1.preview",
            in: view
        )?.isAccessibilityElement == true)

        // A message that fits has nothing to fold, so its header is not a button.
        view.configuration = configuration(card: card(canExpand: false))
        #expect(!header.accessibilityActivate())
        #expect(!header.accessibilityTraits.contains(.button))
        #expect(header.accessibilityValue == nil)

        // The same view drawn again for a plain user message keeps no card identity.
        view.configuration = UserTimelineRowConfiguration(
            text: "Ship it",
            images: [],
            canFork: false,
            onFork: nil,
            itemID: "user-1"
        )
        #expect(view.accessibilityIdentifier == "chat.timeline.user.user-1")
        #expect(header.accessibilityIdentifier == nil)
        #expect(header.accessibilityLabel == nil)
        #expect(header.accessibilityValue == nil)
        #expect(header.accessibilityCustomActions == nil)
        #expect(header.accessibilityTraits.isEmpty)
        #expect(firstSubview(
            withAccessibilityIdentifier: "chat.agent-message.agent-1.preview",
            in: view
        ) == nil)
    }

    /// The header's mark is the sender's identity, and a row reused for a plain
    /// user message keeps neither the agent's icon nor its pending Genmoji.
    @MainActor
    @Test("agent card header draws the sender's Agent icon and drops it on reuse")
    func agentCardHeaderDrawsSenderIdentityAndDropsItOnReuse() throws {
        let origin = MessageOrigin(kind: "session", sessionId: "child", name: "Review", intent: "report")
        let text = "Verdict: the change is ready."

        func configuration(sender: SessionLaunchMetadata?) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: text,
                images: [],
                canFork: false,
                onFork: nil,
                itemID: "agent-1",
                agentMessage: AgentMessageCard(
                    origin: origin,
                    preview: AgentMessageCard.preview(forMarkdown: text).text,
                    isExpanded: true,
                    canExpand: false,
                    sender: sender
                )
            )
        }

        // A sender launched from a saved Agent draws that Agent's emoji.
        let view = UserTimelineRowContentView(
            configuration: configuration(
                sender: SessionLaunchMetadata(agentId: "agent-reviewer", agentIcon: .emoji("\u{1F98A}"))
            )
        )
        let identity = try #require(firstSubview(ofType: IconChoiceUIView.self, in: view))
        // The sender's emoji is drawn pixels now, not a label.
        func shownIcon() throws -> UIImage {
            let icon = try #require(firstSubview(ofType: IconChoiceUIView.self, in: view))
            let imageView = try #require(allSubviews(ofType: UIImageView.self, in: icon).first)
            return try #require(imageView.image)
        }
        func shownIconPNG() throws -> Data {
            try #require(try shownIcon().pngData())
        }
        let senderImage = try shownIcon()
        let senderIcon = try shownIconPNG()
        // It is the emoji, not the default person symbol a Genmoji falls back to,
        // and not the global Pi avatar.
        #expect(!senderImage.isSymbolImage)
        let personSymbol = try #require(EntityIcon.image(.agent(nil), size: 22).pngData())
        #expect(senderIcon != personSymbol)
        // Decorative: the header's label already names the sender.
        #expect(!identity.isAccessibilityElement)

        // A sender the store holds without an Agent reads as the global avatar,
        // not as the previous card's Agent.
        view.configuration = configuration(sender: SessionLaunchMetadata(agentId: nil, agentIcon: nil))
        let globalAvatar = try shownIconPNG()
        #expect(globalAvatar != senderIcon)

        // The same view drawn again for a sender with an Agent, then for a plain
        // user message: reuse leaves no sender identity behind.
        view.configuration = configuration(
            sender: SessionLaunchMetadata(agentId: "agent-reviewer", agentIcon: .emoji("\u{1F98A}"))
        )
        let senderAgain = try shownIconPNG()
        #expect(senderAgain == senderIcon)
        view.configuration = UserTimelineRowConfiguration(
            text: "Ship it",
            images: [],
            canFork: false,
            onFork: nil,
            itemID: "user-1"
        )
        let afterReuse = try shownIconPNG()
        #expect(afterReuse == globalAvatar)
        #expect(firstSubview(ofType: IconChoiceUIView.self, in: view) === identity)
    }

    @MainActor
    @Test("user row keeps reloaded skill-only turns visible as /skill:name")
    func userRowKeepsReloadedSkillOnlyTurnsVisibleAsSlashCommand() throws {
        let raw = """
        <skill name="zwift-coros-sync" location="/Users/example/.pi/agent/skills/zwift-coros-sync/SKILL.md">
        References are relative to /Users/example/.pi/agent/skills/zwift-coros-sync.

        # Zwift–COROS Sync

        Use the standalone CLI.
        </skill>
        """
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: raw,
                images: [],
                canFork: false,
                onFork: nil
            )
        )

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let renderedTextView = try #require(userMessageTextView(in: view))
        let bubble = try #require(userMessageBubbleContainer(in: view))
        #expect(renderedTextView.text == "/skill:zwift-coros-sync")
        #expect(!renderedTextView.isHidden)
        #expect(!bubble.isHidden)
    }

    @MainActor
    @Test("selection-enabled user row passes vertical pans to outer timeline")
    func selectionEnabledUserRowPassesVerticalPansToOuterTimeline() throws {
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = ReviewCommentSelectionRouter { _ in }
        interactionCtx.sessionId = "session-1"
        var config = UserTimelineRowConfiguration(
            text: String(repeating: "Review clients/apple/Oppi/Features/Chat/ChatView.swift\n", count: 40),
            images: [],
            canFork: false,
            onFork: nil
        )
        config.interactionContext = interactionCtx
        let view = UserTimelineRowContentView(configuration: config)

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let textView = try #require(userMessageTextView(in: view))
        #expect(textView.isSelectable)
        #expect(!textView.isScrollEnabled)
        #expect(
            textView.gestureRecognizerShouldBegin(textView.panGestureRecognizer) == false,
            "Selectable non-scrollable user text should pass vertical drags to the outer timeline"
        )
    }

    @MainActor
    @Test(
        "opening a folded agent report lays its text above the table",
        arguments: [ChatTimelineChromeStyle.standard, .conversation]
    )
    func openingFoldedAgentReportLaysTextAboveTable(style: ChatTimelineChromeStyle) throws {
        let report = """
        The MCP conversion and both review repairs are integrated on the branch, rebased onto main, and every gate passed on the simulator and the device.

        | SHA | Subject |
        |---|---|
        | 11736037a | refactor: move MCP Servers, server detail, Add, and sign-in to UIKit |
        | 8920c0e34 | fix: keep MCP rows with their own host and lay out at AX5 |

        The whole branch against main is 22 files.
        """
        let origin = MessageOrigin(kind: "session", sessionId: "child", name: "worker-mcp", intent: "report")
        func configuration(isExpanded: Bool) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: report,
                images: [],
                canFork: false,
                onFork: nil,
                itemID: "agent-1",
                chromeStyle: style,
                agentMessage: AgentMessageCard(
                    origin: origin,
                    preview: AgentMessageCard.preview(forMarkdown: report).text,
                    isExpanded: isExpanded,
                    canExpand: true
                )
            )
        }
        let width: CGFloat = 390
        func layOut(_ view: UIView) {
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: width, height: 0),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            view.frame = CGRect(origin: .zero, size: CGSize(width: width, height: fitted.height))
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        // Folded first, as the timeline draws it, then opened in the same view.
        let view = UserTimelineRowContentView(configuration: configuration(isExpanded: false))
        layOut(view)
        view.configuration = configuration(isExpanded: true)
        layOut(view)

        let table = try #require(firstSubview(ofType: NativeTableBlockView.self, in: view))
        let lead = try #require(
            allSubviews(ofType: UITextView.self, in: view).first {
                $0.attributedText?.string.hasPrefix("The MCP conversion") == true
            }
        )
        let leadFrame = lead.convert(lead.bounds, to: view)
        let tableFrame = table.convert(table.bounds, to: view)
        let leadNeeds = lead.sizeThatFits(CGSize(width: lead.bounds.width, height: .greatestFiniteMagnitude))
        #expect(lead.bounds.height >= leadNeeds.height - 0.5, "lead text is \(lead.bounds.height)pt tall but needs \(leadNeeds.height)pt")
        #expect(tableFrame.minY >= leadFrame.maxY - 0.5, "table \(tableFrame) overlaps lead text \(leadFrame)")
    }

    @MainActor
    @Test("commit pill stays inside the fitted first-row height and opens as a control")
    func commitPillStaysInsideFittedHeightAndOpensAsControl() throws {
        let transport = """
        Is this fix even a real fix?

        Selected commit:
        - SHA: 0486bc75
        - Message: keep first chat row below nav
        """
        var openedPill: UserMessagePathPill?
        var config = UserTimelineRowConfiguration(
            text: transport,
            images: [],
            canFork: false,
            onFork: nil
        )
        config.onOpenPathPill = { pill, _, _ in
            openedPill = pill
        }
        let view = UserTimelineRowContentView(configuration: config)
        let fitted = view.systemLayoutSizeFitting(
            CGSize(width: 358, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        view.bounds = CGRect(origin: .zero, size: CGSize(width: 358, height: fitted.height))
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let pill = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.user.path-pill.0486bc75", in: view)
        )
        let control = try #require(pill as? UIControl)
        #expect(pill.gestureRecognizers?.isEmpty ?? true)
        #expect(pill.frame.minY >= 0)
        #expect(pill.frame.maxY <= view.bounds.maxY + 0.5)
        #expect(control.accessibilityTraits.contains(.button))

        let timeline = AnchoredCollectionView(
            frame: CGRect(x: 0, y: 0, width: 358, height: 400),
            collectionViewLayout: UICollectionViewFlowLayout()
        )
        #expect(
            timeline.touchesShouldCancel(in: control),
            "Touch-down on the commit chip must cancel into a timeline drag"
        )

        control.sendActions(for: .touchUpInside)
        #expect(openedPill == UserMessagePathPill(kind: .gitCommit, path: "0486bc75"))
    }

    @MainActor
    @Test("user rows get a session-file reader only while a client and workspace exist")
    func userRowSessionFileReaderNeedsClientAndWorkspaceAtBuildTime() async throws {
        let sessionId = "user-row-file-reader"
        let item = ChatItem.userMessage(id: "user-1", text: "look at this", timestamp: Date())

        func hasFileReader(connection: ServerConnection, workspaceId: String?) throws -> Bool {
            let harness = makeTimelineHarness(sessionId: sessionId)
            harness.coordinator.apply(
                configuration: makeTimelineConfiguration(
                    sessionId: sessionId,
                    reducer: harness.reducer,
                    toolOutputStore: harness.toolOutputStore,
                    toolArgsStore: harness.toolArgsStore,
                    connection: connection,
                    scrollController: harness.scrollController,
                    audioPlayer: harness.audioPlayer,
                    workspaceId: workspaceId
                ),
                to: harness.collectionView
            )
            let row = try #require(harness.coordinator.userRowConfiguration(itemID: "user-1", item: item))
            return row.fetchWorkspaceFileData != nil
        }

        let connection = ServerConnection()
        #expect(connection.apiClient == nil)
        #expect(try !hasFileReader(connection: connection, workspaceId: "ws-test"))

        #expect(await configureTestConnection(connection, credentials: ServerCredentials(
            host: "127.0.0.1",
            port: 7749,
            token: "test-token",
            name: "Test Server",
            scheme: .https
        )))
        #expect(try hasFileReader(connection: connection, workspaceId: "ws-test"))
        #expect(try !hasFileReader(connection: connection, workspaceId: nil))
    }

    @MainActor
    @Test("pill taps raise typed destination requests with source identity and review scope")
    func pillTapsRaiseTypedDestinationRequests() throws {
        let sessionId = "pill-request"
        let harness = makeTimelineHarness(sessionId: sessionId)
        var requests: [ChatTimelineDestinationRequest] = []
        let router = ReviewCommentSelectionRouter { _ in }
        harness.coordinator.apply(
            configuration: makeTimelineConfiguration(
                sessionId: sessionId,
                reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore,
                toolArgsStore: harness.toolArgsStore,
                connection: harness.connection,
                scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer,
                reviewCommentSelectionRouter: router,
                serverId: "server-1",
                openDestination: { requests.append($0) }
            ),
            to: harness.collectionView
        )
        let host = UIViewController()
        let source = UIView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        host.view.addSubview(source)

        let filePill = UserMessagePathPill(kind: .reviewFile, path: "docs/notes.md")
        harness.coordinator.openUserMessagePathPill(
            UserMessagePathPill(kind: .gitCommit, path: "0486bc75"),
            from: source
        )
        harness.coordinator.openUserMessagePathPill(filePill, from: source)

        #expect(requests.map(\.destination) == [.commitDetail(sha: "0486bc75"), .workspaceFile(filePill)])
        for request in requests {
            #expect(request.serverId == "server-1")
            #expect(request.workspaceId == "ws-test")
            #expect(request.sessionId == sessionId)
            #expect(request.sourceView === source)
            #expect(request.presenter === host)
            guard case .activeSession(let scopedRouter) = request.reviewCommentSelectionScope else {
                Issue.record("Expected the active-session review scope for \(request.destination)")
                continue
            }
            #expect(scopedRouter === router)
        }
    }

    @MainActor
    @Test("pill taps without workspace, presenter, or destination action raise nothing")
    func pillTapsWithoutTargetRaiseNothing() {
        let sessionId = "pill-no-request"
        let harness = makeTimelineHarness(sessionId: sessionId)
        var requests: [ChatTimelineDestinationRequest] = []
        let host = UIViewController()
        let source = UIView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        host.view.addSubview(source)
        let detached = UIView()
        let commit = UserMessagePathPill(kind: .gitCommit, path: "0486bc75")

        func apply(workspaceId: String?, openDestination: ChatTimelineOpenDestination?) {
            harness.coordinator.apply(
                configuration: makeTimelineConfiguration(
                    sessionId: sessionId,
                    reducer: harness.reducer,
                    toolOutputStore: harness.toolOutputStore,
                    toolArgsStore: harness.toolArgsStore,
                    connection: harness.connection,
                    scrollController: harness.scrollController,
                    audioPlayer: harness.audioPlayer,
                    workspaceId: workspaceId,
                    openDestination: openDestination
                ),
                to: harness.collectionView
            )
        }

        apply(workspaceId: nil, openDestination: { requests.append($0) })
        harness.coordinator.openUserMessagePathPill(commit, from: source)
        apply(workspaceId: "", openDestination: { requests.append($0) })
        harness.coordinator.openUserMessagePathPill(commit, from: source)
        apply(workspaceId: "ws-test", openDestination: { requests.append($0) })
        harness.coordinator.openUserMessagePathPill(commit, from: detached)
        apply(workspaceId: "ws-test", openDestination: nil)
        harness.coordinator.openUserMessagePathPill(commit, from: source)

        #expect(requests.isEmpty)
    }

    @MainActor
    @Test("chat composition presents the commit viewer for a commit destination")
    func chatCompositionPresentsCommitViewer() throws {
        let connection = ServerConnection()
        let host = UIViewController()
        // Chat sits under the app root; the router finds it through the trait bridge.
        host.traitOverrides.appRootEnvironment = makeTestAppRoot()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        let source = UIView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        host.view.addSubview(source)

        ChatTimelineDestinationPresenter(connection: connection).open(
            ChatTimelineDestinationRequest(
                destination: .commitDetail(sha: "0486bc75"),
                serverId: "server-1",
                workspaceId: "ws-test",
                sessionId: "commit-pill-present",
                reviewCommentSelectionScope: nil,
                sourceView: source,
                presenter: host
            )
        )

        let presented = try #require(host.presentedViewController as? RouterNavigationController)
        #expect(
            presented.viewControllers.first is CommitDetailViewController,
            "Commit viewer must be the root of a router navigation controller, where its New Session chat pushes"
        )
        #expect(presented.modalPresentationStyle == .pageSheet)
        #expect(presented.sheetPresentationController?.prefersGrabberVisible == true)
    }

    @MainActor
    @Test("path-pill file viewers open the session's checkout; uploads keep their session origin")
    func pathPillFileViewersOpenSessionCheckout() {
        let sessionId = "pill-checkout"
        let connection = ServerConnection()
        connection.setPreviewServerId("server-1")
        connection.sessionStore.switchServer(to: "server-1")
        var session = makeTestSession(id: sessionId, workspaceId: "ws-test")
        session.worktreeId = "wt-agent"
        connection.sessionStore.upsert(session)
        let presenter = ChatTimelineDestinationPresenter(connection: connection)

        func request(_ pill: UserMessagePathPill, workspaceId: String = "ws-test") -> ChatTimelineDestinationRequest {
            ChatTimelineDestinationRequest(
                destination: .workspaceFile(pill),
                serverId: "server-1",
                workspaceId: workspaceId,
                sessionId: sessionId,
                reviewCommentSelectionScope: nil,
                sourceView: UIView(),
                presenter: UIViewController()
            )
        }

        for kind in [UserMessagePathPill.Kind.repoFile, .reviewFile] {
            let pill = UserMessagePathPill(kind: kind, path: "docs/notes.md")
            let reader = presenter.fileContent(for: pill, source: request(pill).panelTarget)
            #expect(reader.source == .workspaceFile, "\(kind)")
            #expect(reader.worktreeId == "wt-agent", "\(kind) must not open main")
            #expect(reader.serverId == "server-1", "\(kind)")
        }

        let otherWorkspace = UserMessagePathPill(kind: .repoFile, path: "docs/notes.md")
        #expect(
            presenter.fileContent(for: otherWorkspace, source: request(otherWorkspace, workspaceId: "ws-other").panelTarget)
                .worktreeId == nil,
            "A worktree from a different workspace must not be applied"
        )

        let uploadPill = UserMessagePathPill(
            kind: .uploadedFile,
            path: ".pi/attachments/\(sessionId)/turn/photo.txt"
        )
        let upload = presenter.fileContent(for: uploadPill, source: request(uploadPill).panelTarget)
        #expect(upload.source == .sessionFile(sessionId: sessionId))
        #expect(upload.worktreeId == nil)
    }

    @MainActor
    @Test("commit quick-action destination pushes onto the viewer's router navigation controller")
    func commitQuickActionDestinationPushesOntoViewerNavigation() async throws {
        let connection = ServerConnection()
        let destination = QuickActionSessionNavDestination.empty(sessionId: "session-from-commit")
        let host = makeTimelineCommitHostController(connection: connection)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try openCommitDestination(destination, in: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let pushed = await waitForTimelineCondition(timeoutMs: 1_200) {
            await MainActor.run {
                host.view.layoutIfNeeded()
                return host.viewControllers.count >= 2
                    && timelineFirstView(ofType: UICollectionView.self, in: host.view)?
                        .accessibilityIdentifier == "chat.timeline"
            }
        }
        #expect(
            pushed,
            "New Session destination must push its chat onto the viewer's stack; navCount=\(host.viewControllers.count)"
        )
    }

    @MainActor
    @Test("a chat opened inside the commit viewer leaves the app's pending quick-session message alone")
    func commitViewerChatDoesNotTakeAppQuickSessionMessage() async throws {
        let connection = ServerConnection()
        let root = makeTestAppRoot()
        root.navigation.pendingQuickSessionMessage = "meant for the session Quick Session opens"
        let host = makeTimelineCommitHostController(connection: connection, root: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try openCommitDestination(.empty(sessionId: "session-from-commit"), in: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let chatMounted = await waitForTimelineCondition(timeoutMs: 1_200) {
            await MainActor.run {
                host.view.layoutIfNeeded()
                return timelineFirstView(ofType: UICollectionView.self, in: host.view)?
                    .accessibilityIdentifier == "chat.timeline"
            }
        }
        #expect(chatMounted, "The commit viewer's New Session chat did not mount")
        // A chat consumes the app's pending message as soon as it appears.
        let kept = await waitForMainActorConditionToStayTrue(for: .milliseconds(600)) {
            host.view.layoutIfNeeded()
            return root.navigation.pendingQuickSessionMessage != nil
        }
        #expect(kept, "A chat inside the commit viewer must not send the app's quick-session message")
    }

    @MainActor
    @Test("commit host restores unsent drafts through New Session")
    func commitHostRestoresUnsentDraftsThroughNewSession() async throws {
        let connection = ServerConnection()
        connection.setPreviewServerId("server")
        connection.sessionStore.switchServer(to: "server")
        connection.sessionStore.upsert(
            makeTestSession(id: "session-from-commit", workspaceId: "ws-test", status: .ready)
        )

        let draftsURL = FileManager.default.temporaryDirectory
            .appending(path: "commit-host-drafts-\(UUID().uuidString).json", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: draftsURL) }
        let store = ComposerDraftStore(fileURL: draftsURL, saveDelay: .seconds(60))
        await store.load()
        let key = try #require(ComposerDraftKey(
            serverID: "server",
            workspaceID: "ws-test",
            sessionID: "session-from-commit"
        ))
        store.setDraft(.init(text: "unsent commit follow-up", repoPointers: []), for: key)

        let destination = QuickActionSessionNavDestination.empty(sessionId: "session-from-commit")
        let host = makeTimelineCommitHostController(connection: connection, composerDraftStore: store)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try openCommitDestination(destination, in: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let restored = await waitForTimelineCondition(timeoutMs: 1_800) {
            await MainActor.run {
                host.view.layoutIfNeeded()
                return composerInputText(in: host.view)?.contains("unsent commit follow-up") == true
            }
        }
        #expect(restored, "New Session from a commit pill must restore the app-owned unsent draft")
    }

    @MainActor
    @Test("commit host updates viewer colors while remaining open")
    func commitHostUpdatesViewerColorsWhileRemainingOpen() async throws {
        let store = ThemeStore(initialSystemColorScheme: .dark)
        store.mode = .system
        store.updateSystemColorScheme(.dark)
        let darkColor = store.activeThemeID.palette.bgDark

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        store.updateSystemColorScheme(.light)
        let lightColor = store.activeThemeID.palette.bgDark
        #expect(!color(darkColor, approximatelyEquals: lightColor, tolerance: 0.08))

        store.updateSystemColorScheme(.dark)
        let liveHost = makeTimelineCommitHostController(
            connection: ServerConnection(),
            root: makeTestAppRoot(themeStore: store)
        )
        let viewer = try #require(liveHost.viewControllers.first)
        window.rootViewController = liveHost
        window.makeKeyAndVisible()
        liveHost.view.layoutIfNeeded()

        store.updateSystemColorScheme(.light)
        let switched = await waitForTimelineCondition(timeoutMs: 800) {
            await MainActor.run {
                liveHost.view.setNeedsLayout()
                liveHost.view.layoutIfNeeded()
                guard let sample = viewer.view.backgroundColor else { return false }
                return color(sample, approximatelyEquals: lightColor, tolerance: 0.12)
            }
        }
        #expect(
            switched,
            "The root theme store must repaint the mounted viewer; sampled \(viewer.view.backgroundColor?.description ?? "nil") expected light \(lightColor)"
        )
    }

    @MainActor
    @Test("user row selected text edit menu prepends Comment")
    func userRowSelectedTextEditMenuPrependsComment() throws {
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = ReviewCommentSelectionRouter { _ in }
        interactionCtx.sessionId = "session-1"
        var config = UserTimelineRowConfiguration(
            text: "Need help with this prompt",
            images: [],
            canFork: false,
            onFork: nil
        )
        config.interactionContext = interactionCtx
        let view = UserTimelineRowContentView(configuration: config)

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let textView = try #require(userMessageTextView(in: view))
        #expect(textView.isSelectable)

        let menu = try #require(view.textLinkDelegate.textView(
            textView,
            editMenuForTextIn: NSRange(location: 0, length: 4),
            suggestedActions: [UIAction(title: "Copy") { _ in }]
        ))

        #expect(timelineActionTitles(in: menu) == ["Comment", "Copy"])
    }

    @MainActor
    @Test("user row uses semantic user bubble colors from the theme")
    func userRowUsesSemanticUserBubbleColors() throws {
        let palette = ThemeRuntimeState.currentPalette()
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello from the dog-color bubble",
                images: [],
                canFork: false,
                onFork: nil
            )
        )

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let bubble = try #require(userMessageBubbleContainer(in: view))
        let textView = try #require(userMessageTextView(in: view))

        #expect(
            color(
                bubble.backgroundColor,
                approximatelyEquals: TimelineSpeakerChrome.userFill(
                    from: palette,
                    increasedContrast: false
                )
            )
        )
        #expect(color(textView.textColor, approximatelyEquals: palette.userMessageText))
        let chevron = try #require(userMessageIconLabel(in: view))
        #expect(color(chevron.textColor, approximatelyEquals: palette.userMessageText))
    }

    @MainActor
    @Test("built-in themes paint no accent strip on the user card")
    func builtInUserCardLeadingEdgeIsUserFill() throws {
        let originalTheme = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalTheme) }
        ThemeRuntimeState.setThemeID(.dark)
        let palette = ThemeRuntimeState.currentPalette()
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello",
                images: [],
                canFork: false,
                onFork: nil,
                increasedContrast: false,
                differentiateWithoutColor: false
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let bubble = try #require(userMessageBubbleContainer(in: view))
        let fill = TimelineSpeakerChrome.userFill(from: palette, increasedContrast: false)
            .resolvedColor(with: view.traitCollection)
        // The retired accent covered x 0..<3 for the full card height.
        for x in [CGFloat(1), 2, 5] {
            let pixel = renderedPixel(of: bubble, at: CGPoint(x: x, y: bubble.bounds.midY))
            #expect(color(pixel, approximatelyEquals: fill, tolerance: 0.02), "x=\(x)")
        }
        #expect(bubble.layer.borderWidth == 0)
        #expect(userMessageYouCaption(in: view)?.isHidden == true)
    }

    @MainActor
    @Test("custom theme userMessageAccent and userMessageBg paint the user card")
    func customThemeAccentPaintsLeadingStrip() throws {
        let originalTheme = ThemeRuntimeState.currentThemeID()
        let name = "speaker-accent-\(UUID().uuidString)"
        defer {
            ThemeRuntimeState.setThemeID(originalTheme)
            CustomThemeStore.delete(name: name)
        }
        CustomThemeStore.save(makeSpeakerTheme(
            name: name,
            userMessageBg: "#203040",
            userMessageAccent: "#ff79c6"
        ))
        ThemeRuntimeState.setThemeID(.custom(name))

        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello",
                images: [],
                canFork: false,
                onFork: nil
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let bubble = try #require(userMessageBubbleContainer(in: view))
        let midY = bubble.bounds.midY
        let strip = renderedPixel(of: bubble, at: CGPoint(x: 1, y: midY))
        let fill = renderedPixel(of: bubble, at: CGPoint(x: 5, y: midY))
        #expect(color(strip, approximatelyEquals: UIColor(red: 1, green: 121 / 255, blue: 198 / 255, alpha: 1), tolerance: 0.02))
        #expect(color(fill, approximatelyEquals: UIColor(red: 32 / 255, green: 48 / 255, blue: 64 / 255, alpha: 1), tolerance: 0.02))
    }

    /// The timeline extends under the navigation bar and composer. A user row
    /// passing under them must keep its measured layout instead of growing by
    /// the safe-area overlap (the card stretched as it scrolled off screen).
    @MainActor
    @Test("user row layout ignores the safe area it scrolls under")
    func userRowLayoutIgnoresSafeAreaOverlap() throws {
        let host = UIViewController()
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 100, left: 0, bottom: 0, right: 0)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func bubbleTop(atY y: CGFloat) throws -> (top: CGFloat, height: CGFloat) {
            let view = UserTimelineRowContentView(
                configuration: UserTimelineRowConfiguration(
                    text: "Hello",
                    images: [],
                    canFork: false,
                    onFork: nil
                )
            )
            host.view.addSubview(view)
            defer { view.removeFromSuperview() }
            view.frame = CGRect(x: 0, y: y, width: 390, height: 60)
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            view.frame.size.height = fitted.height
            view.layoutIfNeeded()
            let bubble = try #require(userMessageBubbleContainer(in: view))
            return (bubble.convert(bubble.bounds, to: view).minY, fitted.height)
        }

        let underBar = try bubbleTop(atY: 0)
        let clear = try bubbleTop(atY: 400)
        #expect(host.view.safeAreaInsets.top >= 100)
        #expect(underBar.top == TimelineSpeakerChrome.userTurnSpacingAbove)
        #expect(underBar.top == clear.top)
        #expect(underBar.height == clear.height)
    }

    @MainActor
    @Test("Increase Contrast uses a stronger user fill and a text-colored border")
    func userRowIncreaseContrastUsesStrongerFillAndBorder() throws {
        let originalTheme = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalTheme) }
        ThemeRuntimeState.setThemeID(.dark)
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello",
                images: [],
                canFork: false,
                onFork: nil,
                increasedContrast: true
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let bubble = try #require(userMessageBubbleContainer(in: view))
        let expected = try #require(TimelineSpeakerChrome.increasedContrastFill(for: .dark))
        #expect(color(bubble.backgroundColor, approximatelyEquals: expected))
        #expect(abs(bubble.layer.borderWidth - TimelineSpeakerChrome.increasedContrastBorderWidth) <= 0.01)
        let border = try #require(bubble.layer.borderColor)
        #expect(color(
            UIColor(cgColor: border),
            approximatelyEquals: ThemePalettes.dark.userMessageText
        ))
    }

    @MainActor
    @Test("Differentiate Without Color shows a You caption on user rows")
    func userRowDifferentiateWithoutColorShowsYouCaption() throws {
        let palette = ThemeRuntimeState.currentPalette()
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello",
                images: [],
                canFork: false,
                onFork: nil,
                differentiateWithoutColor: true
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let caption = try #require(userMessageYouCaption(in: view))
        #expect(caption.isHidden == false)
        #expect(caption.text == "You")
        #expect(color(caption.textColor, approximatelyEquals: palette.userMessageText))
    }

    @MainActor
    @Test("The You caption grows with the text size")
    func youCaptionFollowsTheTextSize() async throws {
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "Hello",
                images: [],
                canFork: false,
                onFork: nil,
                differentiateWithoutColor: true
            )
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let host = UIViewController()
        host.view.addSubview(view)
        view.frame = host.view.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { host.traitOverrides.remove(UITraitPreferredContentSizeCategory.self); hideTestWindow(window); window.rootViewController = nil }

        // A label takes a new text size on the pass after the trait changes.
        func settle(_ category: UIContentSizeCategory, until done: () -> Bool) async {
            host.traitOverrides.preferredContentSizeCategory = category
            for _ in 0..<150 {
                view.layoutIfNeeded()
                if done() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let caption = try #require(userMessageYouCaption(in: view))
        await settle(.large) { caption.font.pointSize == 11 }
        let standard = caption.font.pointSize
        #expect(standard == 11)

        await settle(.accessibilityExtraExtraExtraLarge) { caption.font.pointSize > standard * 2 }
        #expect(caption.font.pointSize > standard * 2, "the caption stayed \(caption.font.pointSize) pt at AX5")
    }

    @MainActor
    @Test("Review Repo and Commit pills use userMessageText for icon and prefix")
    func userCardPathPillsUseUserMessageTextForGlyphAndPrefix() throws {
        let palette = ThemeRuntimeState.currentPalette()
        let text = UserMessageAttachmentPresentation.makeDisplayText(
            text: "Please inspect",
            pendingAttachments: [],
            pendingRepoPointers: [
                PendingFileReference(path: "docs/notes.md", isDirectory: false, kind: .reviewFile),
                PendingFileReference(path: "Sources/App.swift", isDirectory: false, kind: .workspaceFile),
                PendingFileReference(
                    path: "9b82f81",
                    isDirectory: false,
                    kind: .gitCommit,
                    commitMessage: "Clarify the reply"
                )
            ]
        )
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: text,
                images: [],
                canFork: false,
                onFork: nil
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 280)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let cases: [(id: String, prefix: String, kind: UserMessagePathPill.Kind)] = [
            ("chat.user.path-pill.docs/notes.md", "Review", .reviewFile),
            ("chat.user.path-pill.Sources/App.swift", "Repo", .repoFile),
            ("chat.user.path-pill.9b82f81", "Commit", .gitCommit)
        ]
        for item in cases {
            let expected = UserTimelinePathPillChrome.glyphAndTextColor(for: item.kind, palette: palette)
            let pill = try #require(firstSubview(withAccessibilityIdentifier: item.id, in: view))
            let prefix = try #require(
                allSubviews(ofType: UILabel.self, in: pill).first { $0.text == item.prefix }
            )
            let icon = try #require(allSubviews(ofType: UIImageView.self, in: pill).first)
            #expect(color(prefix.textColor, approximatelyEquals: expected))
            #expect(color(icon.tintColor, approximatelyEquals: expected))
            #expect(!color(prefix.textColor, approximatelyEquals: palette.cyan))
            #expect(!color(prefix.textColor, approximatelyEquals: palette.purple))
            #expect(!color(prefix.textColor, approximatelyEquals: palette.orange))
            let backgroundAlpha = pill.backgroundColor?.cgColor.alpha ?? 0
            #expect(backgroundAlpha < 0.02)
        }
    }

    @MainActor
    @Test("user row renders GFM tables with NativeTableBlockView instead of ASCII pipes")
    func userRowRendersGFMTablesWithNativeTableView() throws {
        let markdown = """
        Complexity is concentrated.

        | Tree | Files | Lines |
        |------|------:|------:|
        | `server/src/**/*.ts` | 245 | 84,865 |
        | `clients/apple/**/*.swift` (tests, E2E, perf, Mac included) | 1,002 | 353,511 |
        """
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: markdown,
                images: [],
                canFork: false,
                onFork: nil
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let table = try #require(firstSubview(ofType: NativeTableBlockView.self, in: view))
        #expect(table.accessibilityIdentifier == "markdown.table")
        #expect(table.bounds.height > 1)

        let textView = try #require(userMessageTextView(in: view))
        let rendered = textView.text ?? ""
        #expect(rendered.contains("Complexity is concentrated."))
        #expect(!rendered.contains("Tree | Files | Lines"))
        #expect(!rendered.contains("────"))
    }

    @MainActor
    @Test("user row renders a simple HTML table as NativeTableBlockView")
    func userRowRendersSimpleHTMLTable() throws {
        let markdown = """
        Summary

        <table>
        <tr><th>Path</th><th>Lines</th></tr>
        <tr><td>a.ts</td><td>12</td></tr>
        </table>
        """
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: markdown,
                images: [],
                canFork: false,
                onFork: nil
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        #expect(firstSubview(ofType: NativeTableBlockView.self, in: view) != nil)
        let textView = try #require(userMessageTextView(in: view))
        #expect(!(textView.text ?? "").contains("<table>"))
    }

    @MainActor
    @Test("user row renders a table-only prompt without ASCII fallback")
    func userRowRendersTableOnlyPrompt() throws {
        let markdown = """
        | Path | Lines |
        | --- | ---: |
        | a.ts | 12 |
        """
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: markdown,
                images: [],
                canFork: false,
                onFork: nil
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let table = try #require(firstSubview(ofType: NativeTableBlockView.self, in: view))
        #expect(table.bounds.height > 1)
        let textView = try #require(userMessageTextView(in: view))
        #expect(textView.isHidden)
        #expect(!(textView.text ?? "").contains("Path | Lines"))
    }

    @MainActor
    @Test("user row hides generic photo badge when inline uploaded image preview is available")
    func userRowHidesGenericPhotoBadgeWhenInlineUploadedImagePreviewIsAvailable() async throws {
        let pngData = try #require(makeTestImage().pngData())
        let text = "[[oppi-attachments:b:photos=1]]\nAttached files:\n- image-1.png: .pi/attachments/demo/image-1.png"
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: text,
                images: [],
                fetchWorkspaceFileData: { _ in pngData },
                canFork: false,
                onFork: nil
            )
        )

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let inlineThumbnail = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.user.inline-path-thumbnail.0", in: view)
        )
        #expect(!inlineThumbnail.isHidden)
        #expect(!allLabelTexts(in: view).contains("1 photo"))
    }

    @MainActor
    @Test("user row renders uploaded SVG thumbnail through shared web preview")
    func userRowRendersUploadedSVGThumbnailThroughSharedWebPreview() async throws {
        let svg = """
        <svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"80\">
          <rect width=\"120\" height=\"80\" fill=\"#7c3aed\"/>
        </svg>
        """
        let attachment = ImageAttachment(data: Data(svg.utf8).base64EncodedString(), mimeType: "image/svg+xml")
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "",
                images: [attachment],
                canFork: false,
                onFork: nil
            )
        )

        let host = UIViewController()
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        let window = makeTestWindow(frame: host.view.frame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        view.frame = host.view.bounds
        host.view.addSubview(view)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let rendered = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            view.setNeedsLayout()
            view.layoutIfNeeded()
            guard let thumbnail = firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: view) else {
                return false
            }
            let hasNativePreview = firstSubview(ofType: AnimatedImageWebContainerView.self, in: thumbnail) != nil
            let hasHostedPreview = thumbnail.subviews.contains { String(describing: type(of: $0)).contains("Hosting") }
            return hasNativePreview && !hasHostedPreview && abs(thumbnail.bounds.width - 80) < 0.5 && abs(thumbnail.bounds.height - 80) < 0.5
        }

        #expect(rendered, "Uploaded SVG thumbnail should stay square and use the shared preview path")
    }

    @MainActor
    @Test("UIKit attachment thumbnails downsample static images, animate GIFs, and expose decode failures")
    func nativeAttachmentThumbnailContentAndTaps() async throws {
        let png = try #require(makeTestImage().pngData())
        let gif = "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
        let view = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "",
            images: [
                ImageAttachment(data: png.base64EncodedString(), mimeType: "image/png"),
                ImageAttachment(data: gif, mimeType: "image/gif"),
                ImageAttachment(data: Data("not an image".utf8).base64EncodedString(), mimeType: "application/octet-stream"),
                ImageAttachment(data: "a", mimeType: "image/png"),
            ],
            canFork: false,
            onFork: nil
        ))
        let thumbnails = try (0..<4).map { index in
            try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.\(index)", in: view))
        }
        #expect(firstSubview(ofType: UIActivityIndicatorView.self, in: thumbnails[0]) != nil)
        let rendered = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            firstSubview(ofType: UIImageView.self, in: thumbnails[0])?.image != nil
                && firstSubview(ofType: InlineAnimatedRasterView.self, in: thumbnails[1]) != nil
                && allLabelTexts(in: thumbnails[2]).contains("Image preview unavailable")
        }
        #expect(rendered)
        let image = try #require(firstSubview(ofType: UIImageView.self, in: thumbnails[0])?.image?.cgImage)
        #expect(max(image.width, image.height) <= 512)
        for index in 0..<2 {
            let content = try #require(thumbnails[index].subviews.first)
            #expect(content.isUserInteractionEnabled)
            #expect(content.gestureRecognizers?.count == 1)
        }
        #expect(firstSubview(ofType: UIImageView.self, in: thumbnails[3])?.image != nil)
        #expect(thumbnails[2].subviews.first?.isUserInteractionEnabled == false)
        for thumbnail in thumbnails {
            assertNoSwiftUIHosting(in: thumbnail)
            #expect(firstSubview(ofType: UIActivityIndicatorView.self, in: thumbnail) == nil)
        }
    }

    @MainActor
    @Test("a stored attachment thumbnail is decoded once and reused across row configures")
    func storedAttachmentThumbnailReusesCachedDecode() async throws {
        ImageDecodeCache.removeAll()
        defer { ImageDecodeCache.removeAll() }
        let png = try #require(makeTestImage().pngData())
        let attachmentID = "att_user_cached_thumbnail"
        let counter = StoredAttachmentFetchCounter()
        func configuration() -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(
                text: "",
                images: [ImageAttachment(
                    data: "",
                    mimeType: "image/png",
                    attachmentId: attachmentID,
                    attachmentSessionId: "session-owner",
                    width: 120,
                    height: 90
                )],
                fetchSessionAttachment: { requestedID, sessionID in
                    await counter.increment()
                    #expect(requestedID == attachmentID)
                    #expect(sessionID == "session-owner")
                    return png
                },
                canFork: false,
                onFork: nil
            )
        }

        func thumbnailImage(in view: UIView) -> UIImage? {
            guard let container = firstSubview(
                withAccessibilityIdentifier: "chat.user.thumbnail.0",
                in: view
            ) else { return nil }
            return firstSubview(ofType: UIImageView.self, in: container)?.image
        }

        let first = UserTimelineRowContentView(configuration: configuration())
        let firstRendered = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            thumbnailImage(in: first) != nil
        }
        #expect(firstRendered)
        #expect(await counter.value() == 1)

        // The id is content-addressed, so the second configure draws the cached thumbnail
        // instead of downloading the image again.
        let second = UserTimelineRowContentView(configuration: configuration())
        let secondRendered = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            thumbnailImage(in: second) != nil
        }
        #expect(secondRendered)
        #expect(await counter.value() == 1)
    }

    @MainActor
    @Test("static and animated image path pills keep the path handler as their only tap owner", arguments: [false, true])
    func nativePathThumbnailKeepsPathTap(animated: Bool) async throws {
        let png = try #require(makeTestImage().pngData())
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\"/></svg>".utf8)
        let path = animated ? "images/demo.svg" : "images/demo.png"
        let view = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Attached files:\n- \((path as NSString).lastPathComponent): \(path)",
            images: [],
            fetchWorkspaceFileData: { _ in animated ? svg : png },
            canFork: false,
            onFork: nil
        ))
        let thumbnail = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.inline-path-thumbnail.0", in: view))
        let rendered = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            if animated { return firstSubview(ofType: AnimatedImageWebContainerView.self, in: thumbnail) != nil }
            return firstSubview(ofType: UIImageView.self, in: thumbnail)?.image != nil
        }
        #expect(rendered)
        #expect(thumbnail.gestureRecognizers?.count == 1)
        #expect(thumbnail.subviews.first?.isUserInteractionEnabled == false)
        #expect(thumbnail.subviews.first?.gestureRecognizers?.isEmpty != false)
        assertNoSwiftUIHosting(in: thumbnail)
    }

    @MainActor
    private func assertNoSwiftUIHosting(in view: UIView) {
        #expect(!String(describing: type(of: view)).contains("Hosting"))
        var responder: UIResponder? = view
        while let current = responder {
            #expect(!String(describing: type(of: current)).contains("UIHostingController"))
            responder = current.next
        }
        for child in view.subviews { assertNoSwiftUIHosting(in: child) }
    }

    @MainActor
    @Test("user row suppresses duplicate uploaded image inline preview when local image is present")
    func userRowSuppressesDuplicateUploadedImageInlinePreviewWhenLocalImageIsPresent() throws {
        let imageData = try #require(makeTestImage().pngData())
        let attachment = ImageAttachment(data: imageData.base64EncodedString(), mimeType: "image/png")
        let text = "Attached files:\n- image-1.png: .pi/attachments/demo/image-1.png"
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: text,
                images: [attachment],
                fetchWorkspaceFileData: { _ in imageData },
                canFork: false,
                onFork: nil
            )
        )

        view.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        #expect(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: view) != nil)
        #expect(firstSubview(withAccessibilityIdentifier: "chat.user.inline-path-thumbnail.0", in: view) == nil)
    }

    @MainActor
    @Test("an image-only message is just its thumbnails, also after reuse with text")
    func imageOnlyMessageDrawsNoEmptyCard() throws {
        let image = ImageAttachment(data: "aGVsbG8=", mimeType: "image/png")
        func configuration(text: String, images: [ImageAttachment]) -> UserTimelineRowConfiguration {
            UserTimelineRowConfiguration(text: text, images: images, canFork: false, onFork: nil)
        }
        let imageOnly = configuration(text: "", images: [image])
        let view = UserTimelineRowContentView(configuration: imageOnly)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(view)
        defer { hideTestWindow(window); window.rootViewController = nil }

        let bubble = try #require(userMessageBubbleContainer(in: view))
        let strip = try #require(
            Mirror(reflecting: view).children.first { $0.label == "imageStrip" }?.value as? UIView
        )
        // Measures and lays the row out at the timeline's width, as the list does.
        func fittedHeight() -> CGFloat {
            let height = view.systemLayoutSizeFitting(
                CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
            view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            view.layoutIfNeeded()
            return height
        }

        // Whitespace counts as no text: one image, two images, or a blank message
        // around an image end at the thumbnails, with no card under them.
        for config in [
            imageOnly,
            configuration(text: "  \n ", images: [image]),
            configuration(text: "", images: [image, image]),
        ] {
            view.configuration = config
            let height = fittedHeight()
            #expect(bubble.isHidden)
            #expect(!strip.isHidden)
            #expect(height == strip.frame.maxY, "row is \(height) pt; the thumbnails end at \(strip.frame.maxY)")
        }
        let imageOnlyHeight = fittedHeight()

        // Reused for a message with text, the card comes back below the image.
        view.configuration = configuration(text: "What is this?", images: [image])
        let withTextHeight = fittedHeight()
        #expect(!bubble.isHidden)
        #expect(bubble.frame.height > 0)
        #expect(bubble.frame.minY > strip.frame.maxY)
        #expect(withTextHeight == bubble.frame.maxY)

        // Reused for text only: the strip goes and the card stays.
        view.configuration = configuration(text: "Hello", images: [])
        _ = fittedHeight()
        #expect(strip.isHidden)
        #expect(!bubble.isHidden)

        // And back to an image-only message: the card goes away again.
        view.configuration = imageOnly
        #expect(fittedHeight() == imageOnlyHeight)
        #expect(bubble.isHidden)
    }

    @MainActor
    @Test("Differentiate Without Color keeps the You card under an image-only message")
    func imageOnlyMessageKeepsYouCaptionCard() throws {
        let view = UserTimelineRowContentView(
            configuration: UserTimelineRowConfiguration(
                text: "",
                images: [ImageAttachment(data: "aGVsbG8=", mimeType: "image/png")],
                canFork: false,
                onFork: nil,
                differentiateWithoutColor: true
            )
        )
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        view.layoutIfNeeded()

        #expect(userMessageBubbleContainer(in: view)?.isHidden == false)
        #expect(userMessageYouCaption(in: view)?.isHidden == false)
    }

    @MainActor
    @Test("user row reconfigure keeps thumbnail view identity for same images")
    func userRowReconfigureKeepsThumbnailViewIdentityForSameImages() throws {
        let image = ImageAttachment(data: "aGVsbG8=", mimeType: "image/png")
        let configuration = UserTimelineRowConfiguration(
            text: "",
            images: [image],
            canFork: false,
            onFork: nil,
        )

        let view = UserTimelineRowContentView(configuration: configuration)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let firstThumbnail = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: view)
        )

        view.configuration = configuration
        view.setNeedsLayout()
        view.layoutIfNeeded()

        let secondThumbnail = try #require(
            firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: view)
        )

        #expect(firstThumbnail === secondThumbnail)
    }

    @MainActor
    @Test("detached mid-history anchor survives raster image Done dismissal")
    func detachedMidHistoryAnchorSurvivesRasterImageDoneDismissal() async throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        let anchor = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        ToolTimelineRowPresentationHelpers.presentFullScreenImage(makeTestImage(), from: fixture.sourceView)
        let navigation = try #require(fixture.host.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageViewController)
        viewer.loadViewIfNeeded()

        let imageScrollView = try #require(firstSubview(ofType: UIScrollView.self, in: viewer.view))
        imageScrollView.setZoomScale(2, animated: false)
        imageScrollView.contentOffset = CGPoint(x: 18, y: 24)
        #expect(await fixture.waitForPreviewPresentation())
        fixture.assertReadingAnchorWithoutDrivingLayout(anchor, phase: "presentation")

        let done = try #require(viewer.navigationItem.leftBarButtonItem)
        _ = UIApplication.shared.sendAction(
            try #require(done.action),
            to: done.target,
            from: done,
            for: nil
        )

        #expect(await fixture.waitForPreviewDismissal())
        fixture.assertReadingAnchor(anchor)
    }

    @MainActor
    @Test("detached mid-history anchor survives data-image custom swipe dismissal")
    func detachedMidHistoryAnchorSurvivesDataImageCustomSwipeDismissal() async throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        let anchor = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        let svg = Data("<svg xmlns='http://www.w3.org/2000/svg' width='120' height='80'></svg>".utf8)
        FullScreenImageDataPreviewPresenter.present(
            data: svg,
            mimeType: "image/svg+xml",
            from: fixture.host
        )
        let navigation = try #require(fixture.host.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageDataPreviewViewController)
        viewer.loadViewIfNeeded()

        #expect(await fixture.waitForPreviewPresentation())
        fixture.assertReadingAnchorWithoutDrivingLayout(anchor, phase: "data-image presentation")
        let swipeInstaller = try #require(
            viewer.view.gestureRecognizers?.compactMap { $0.delegate as? HorizontalBackSwipeGestureInstaller }.first
        )
        swipeInstaller.handleNavigationSwipeEnded(
            translation: CGSize(width: 0, height: 180),
            in: viewer.view
        )

        #expect(await fixture.waitForPreviewDismissal())
        fixture.assertReadingAnchor(anchor)
    }

    @MainActor
    @Test("detached mid-history anchor survives native sheet dismissal lifecycle")
    func detachedMidHistoryAnchorSurvivesNativeSheetDismissalLifecycle() async throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        let anchor = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        FullScreenImageViewController.present(image: makeTestImage(), from: fixture.host)
        _ = try #require(fixture.host.presentedViewController)

        #expect(await fixture.waitForPreviewPresentation())
        fixture.assertReadingAnchorWithoutDrivingLayout(anchor, phase: "native-sheet presentation")
        let remounted = fixture.remountTimelineWhilePreviewIsOpen()
        fixture.host.dismiss(animated: false)

        #expect(await fixture.waitForPreviewDismissal())
        fixture.assertReadingAnchor(
            anchor,
            collectionView: remounted.collectionView,
            coordinator: remounted.coordinator
        )
    }

    @MainActor
    @Test("attached image return stays on the live tail")
    func attachedImageReturnStaysOnLiveTail() async throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        fixture.prepareAttachedTail()
        FullScreenImageViewController.present(image: makeTestImage(), from: fixture.host)
        _ = try #require(fixture.host.presentedViewController)

        #expect(await fixture.waitForPreviewPresentation())
        fixture.assertAttachedToTailWithoutDrivingLayout(phase: "presentation")
        fixture.host.dismiss(animated: false)

        #expect(await fixture.waitForPreviewDismissal())
        fixture.assertAttachedToTail()
    }

    @MainActor
    @Test("queued attached-tail restoration cancels when touch starts after image dismissal")
    func queuedAttachedTailRestorationCancelsWhenTouchStarts() async throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        fixture.prepareAttachedTail()
        await Task.yield()
        await Task.yield()
        let restoration = try #require(
            TimelineScrollCoordinator.captureImagePreviewViewport(from: fixture.host)
        )
        restoration.restore()

        fixture.coordinator.scrollViewWillBeginDragging(fixture.collectionView)
        fixture.scrollController.detachFromBottomForUserScroll()
        if let anchoredCollectionView = fixture.collectionView as? AnchoredCollectionView {
            // Real tracking bypasses detached-anchor correction. Unit tests
            // cannot set UIKit's read-only gesture flags, so mirror that state.
            anchoredCollectionView.isDetachedFromBottom = false
            anchoredCollectionView.clearDetachedAnchor()
            anchoredCollectionView.layoutIfNeeded()
        }
        let touchedOffsetY = TimelineOffsetController.clampedOffsetY(
            fixture.collectionView.contentOffset.y - 180,
            in: fixture.collectionView
        )
        fixture.collectionView.contentOffset.y = touchedOffsetY
        fixture.coordinator.scrollViewDidEndDragging(
            fixture.collectionView,
            willDecelerate: false
        )

        try? await Task.sleep(for: .milliseconds(80))

        #expect(!fixture.scrollController.isUserInteracting)
        #expect(!fixture.scrollController.isCurrentlyNearBottom)
        #expect(
            abs(fixture.collectionView.contentOffset.y - touchedOffsetY) <= 1,
            "Every deferred pass from the canceled preview must stay invalid after a completed drag"
        )
    }

    @MainActor
    @Test("failed image presentation releases viewport freeze ownership")
    func failedImagePresentationReleasesViewportFreezeOwnership() async throws {
        let rejectingHost = RejectingImagePreviewHostController()
        let fixture = ImagePreviewTimelineFixture(host: rejectingHost)
        defer { fixture.teardown() }

        _ = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        let navigation = FullScreenImageViewController.makeSlideDownController(image: makeTestImage())
        ImagePreviewPresentationCoordinator.present(navigation, from: rejectingHost)
        await Task.yield()
        await Task.yield()

        #expect(rejectingHost.rejectedController === navigation)
        fixture.scrollController.updateNearBottom(true)
        #expect(
            fixture.scrollController.isCurrentlyNearBottom,
            "An aborted presentation must release the detached-intent freeze"
        )
    }

    @MainActor
    @Test("window growth remount maps a full-order image target into the rendered suffix")
    func windowGrowthRemountMapsFullOrderImageTargetIntoRenderedSuffix() async throws {
        let originalAllItems = makeImagePreviewTimelineItems(prefix: "original", count: 240)
        let fixture = ImagePreviewTimelineFixture(
            items: Array(originalAllItems.suffix(80)),
            fullTimelineItemIDs: originalAllItems.map(\.id)
        )
        defer { fixture.teardown() }

        let originalAnchor = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        FullScreenImageViewController.present(image: makeTestImage(), from: fixture.host)
        #expect(await fixture.waitForPreviewPresentation())

        let ordinalText = try #require(originalAnchor.itemID.split(separator: "-").last)
        let ordinal = try #require(Int(ordinalText))
        let replacementAllItems = makeImagePreviewTimelineItems(prefix: "replacement", count: 300)
        let remounted = fixture.remountTimelineWhilePreviewIsOpen(
            items: Array(replacementAllItems.suffix(80)),
            fullTimelineItemIDs: replacementAllItems.map(\.id)
        )
        let fullOrderTargetID = "replacement-\(ordinal)"
        #expect(!remounted.coordinator.currentIDs.contains(fullOrderTargetID))
        let renderedFallbackID = try #require(remounted.coordinator.currentIDs.first)
        #expect(renderedFallbackID == "replacement-220")

        // A remounted suffix can initially settle on its own nearby context.
        // Restoration must correct from there without jumping to the live tail.
        remounted.collectionView.scrollToItem(
            at: IndexPath(item: 12, section: 0),
            at: .top,
            animated: false
        )
        remounted.collectionView.layoutIfNeeded()
        fixture.host.dismiss(animated: false)

        #expect(await fixture.waitForPreviewDismissal())
        fixture.assertReadingAnchor(
            ImagePreviewTimelineFixture.ReadingAnchor(
                itemID: renderedFallbackID,
                viewportRelativeY: originalAnchor.viewportRelativeY
            ),
            collectionView: remounted.collectionView,
            coordinator: remounted.coordinator
        )
    }

    @MainActor
    @Test("interrupted image presentation cleanup releases viewport ownership")
    func interruptedImagePresentationCleanupReleasesViewportOwnership() throws {
        let fixture = ImagePreviewTimelineFixture()
        defer { fixture.teardown() }

        _ = try fixture.exerciseUpThenDownAndCaptureMidHistoryAnchor()
        let navigation = try #require(
            FullScreenImageViewController.makeSlideDownController(image: makeTestImage())
                as? ImagePreviewNavigationController
        )
        navigation.preserveTimelineViewport(from: fixture.host)

        // UIKit transition cancellation is routed through this lifecycle seam.
        navigation.presentationDidAbort()

        fixture.scrollController.updateNearBottom(true)
        #expect(fixture.scrollController.isCurrentlyNearBottom)
    }

    @MainActor
    @Test("conversation chrome trail-aligns user images, sizes single larger than multi, and scrolls overflowing strips to the trailing end")
    func conversationChromeTrailAlignsUserImagesAndSizesThumbnails() async throws {
        let png = try #require(makeTestImage().pngData())
        let image = ImageAttachment(data: png.base64EncodedString(), mimeType: "image/png")

        func layOut(_ view: UserTimelineRowContentView, width: CGFloat) {
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            view.frame = CGRect(x: 0, y: 0, width: width, height: fitted.height)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        // 1. Single photo + text on iPhone (361pt) and iPad mini (712pt) widths.
        for width in [CGFloat(361), 712] {
            let view = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
                text: "Does this look like a good cover photo?",
                images: [image],
                canFork: false,
                onFork: nil,
                chromeStyle: .conversation
            ))
            layOut(view, width: width)

            let bubble = try #require(userMessageBubbleContainer(in: view))
            let strip = try #require(
                Mirror(reflecting: view).children.first { $0.label == "imageStrip" }?.value as? UIScrollView
            )
            let thumb = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: view))

            let bubbleFrame = bubble.convert(bubble.bounds, to: view)
            let stripFrame = strip.convert(strip.bounds, to: view)
            let thumbFrame = thumb.convert(thumb.bounds, to: view)

            #expect(abs(thumb.bounds.width - 200) < 0.5)
            #expect(abs(thumb.bounds.height - 200) < 0.5)
            #expect(abs(bubbleFrame.maxX - width) < 0.5)
            #expect(abs(stripFrame.maxX - bubbleFrame.maxX) < 0.5)
            #expect(abs(thumbFrame.maxX - bubbleFrame.maxX) < 0.5)

            let decoded = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
                firstSubview(ofType: UIActivityIndicatorView.self, in: thumb) == nil
                    && firstSubview(ofType: UIImageView.self, in: thumb)?.image != nil
            }
            #expect(decoded)
            let imageView = try #require(firstSubview(ofType: UIImageView.self, in: thumb))
            #expect(imageView.contentMode == .scaleAspectFill)
            let tapOwner = try #require(thumb.subviews.first)
            #expect(tapOwner.isUserInteractionEnabled)
            #expect(tapOwner.gestureRecognizers?.count == 1)
        }

        // 2. Four photos + text: overflows on iPhone (scrolls to trailing end), fits flush right on iPad mini.
        let fourImages = [image, image, image, image]
        let iphoneMulti = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Four shots from the trip",
            images: fourImages,
            canFork: false,
            onFork: nil,
            chromeStyle: .conversation
        ))
        layOut(iphoneMulti, width: 361)
        let iphoneBubble = try #require(userMessageBubbleContainer(in: iphoneMulti))
        let iphoneStrip = try #require(
            Mirror(reflecting: iphoneMulti).children.first { $0.label == "imageStrip" }?.value as? UIScrollView
        )
        let lastThumb = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.3", in: iphoneMulti))
        #expect(abs(lastThumb.bounds.width - 120) < 0.5)
        #expect(abs(lastThumb.bounds.height - 120) < 0.5)
        #expect(iphoneStrip.contentSize.width > iphoneStrip.bounds.width)
        let expectedOffset = iphoneStrip.contentSize.width - iphoneStrip.bounds.width
        #expect(abs(iphoneStrip.contentOffset.x - expectedOffset) < 1)
        #expect(
            abs(lastThumb.convert(lastThumb.bounds, to: iphoneMulti).maxX
                - iphoneBubble.convert(iphoneBubble.bounds, to: iphoneMulti).maxX) < 1
        )

        let ipadMulti = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Four shots from the trip",
            images: fourImages,
            canFork: false,
            onFork: nil,
            chromeStyle: .conversation
        ))
        layOut(ipadMulti, width: 712)
        let ipadBubble = try #require(userMessageBubbleContainer(in: ipadMulti))
        let ipadStrip = try #require(
            Mirror(reflecting: ipadMulti).children.first { $0.label == "imageStrip" }?.value as? UIScrollView
        )
        let ipadLastThumb = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.3", in: ipadMulti))
        #expect(abs(ipadStrip.contentOffset.x) < 0.5)
        #expect(
            abs(ipadLastThumb.convert(ipadLastThumb.bounds, to: ipadMulti).maxX
                - ipadBubble.convert(ipadBubble.bounds, to: ipadMulti).maxX) < 0.5
        )

        // 3. Photo-only (no text): bubble hidden, thumbnail still trail-aligned.
        let photoOnly = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "",
            images: [image],
            canFork: false,
            onFork: nil,
            chromeStyle: .conversation
        ))
        layOut(photoOnly, width: 361)
        #expect(userMessageBubbleContainer(in: photoOnly)?.isHidden == true)
        let soloThumb = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: photoOnly))
        #expect(abs(soloThumb.convert(soloThumb.bounds, to: photoOnly).maxX - 361) < 0.5)

        // 4. Standard chrome stays untouched (80pt square, 24pt leading inset), and switching styles updates cleanly.
        photoOnly.configuration = UserTimelineRowConfiguration(
            text: "",
            images: [image],
            canFork: false,
            onFork: nil,
            chromeStyle: .standard
        )
        layOut(photoOnly, width: 361)
        let standardThumb = try #require(firstSubview(withAccessibilityIdentifier: "chat.user.thumbnail.0", in: photoOnly))
        #expect(abs(standardThumb.bounds.width - 80) < 0.5)
        #expect(abs(standardThumb.bounds.height - 80) < 0.5)
        #expect(abs(standardThumb.convert(standardThumb.bounds, to: photoOnly).minX - 24) < 0.5)
    }

    @MainActor
    @Test("conversation chrome hugs file pills and upload badges tightly at the trailing edge")
    func conversationChromeHugsFilePillsAndUploadBadgesAtTrailingEdge() throws {
        func layOut(_ view: UserTimelineRowContentView, width: CGFloat) {
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            view.frame = CGRect(x: 0, y: 0, width: width, height: fitted.height)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        // File-only message on iPad width hugs the pill instead of stretching to 82% row width.
        let fileOnly = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Attached files:\n- spec.md: .pi/attachments/demo/spec.md",
            images: [],
            canFork: false,
            onFork: nil,
            chromeStyle: .conversation
        ))
        layOut(fileOnly, width: 712)
        let fileBubble = try #require(userMessageBubbleContainer(in: fileOnly))
        let fileBubbleFrame = fileBubble.convert(fileBubble.bounds, to: fileOnly)
        #expect(abs(fileBubbleFrame.maxX - 712) < 0.5)
        #expect(fileBubbleFrame.width < 260, "File-only bubble stretched to \(fileBubbleFrame.width)pt on iPad")

        // Upload badge + longer text stays compact (does not stretch badge to full bubble width).
        let withBadge = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "[[oppi-attachments:b:uploadedFiles=2]]\nPlease compare these two uploaded reports in detail and list every difference.",
            images: [],
            canFork: false,
            onFork: nil,
            chromeStyle: .conversation
        ))
        layOut(withBadge, width: 712)
        let badgeBubble = try #require(userMessageBubbleContainer(in: withBadge))
        let badgeBubbleFrame = badgeBubble.convert(badgeBubble.bounds, to: withBadge)
        #expect(abs(badgeBubbleFrame.maxX - 712) < 0.5)
        let badgeLabel = try #require(allSubviews(ofType: UILabel.self, in: withBadge).first { $0.text == "2 uploads" })
        let badgeCapsule = try #require(badgeLabel.superview?.superview)
        #expect(badgeCapsule.bounds.width < badgeBubbleFrame.width * 0.5, "Upload badge stretched to \(badgeCapsule.bounds.width)pt")
    }

    @MainActor
    private func makeTestImage() -> UIImage {
        let size = CGSize(width: 120, height: 80)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}

@MainActor
private final class ImagePreviewTimelineFixture {
    struct ReadingAnchor {
        let itemID: String
        let viewportRelativeY: CGFloat
    }

    let windowed: WindowedTimelineHarness
    let host: UIViewController
    let sourceView = UIView()
    let items: [ChatItem]
    let fullTimelineItemIDs: [String]

    var collectionView: UICollectionView { windowed.collectionView }
    var coordinator: ChatTimelineController { windowed.coordinator }
    var scrollController: ChatScrollController { windowed.scrollController }

    init(
        host: UIViewController = UIViewController(),
        items: [ChatItem]? = nil,
        fullTimelineItemIDs: [String]? = nil
    ) {
        let resolvedItems = items ?? makeImagePreviewTimelineItems(
            prefix: "assistant-history",
            count: 90
        )
        self.items = resolvedItems
        self.fullTimelineItemIDs = fullTimelineItemIDs ?? resolvedItems.map(\.id)
        windowed = makeWindowedTimelineHarness(
            sessionId: "image-preview-return-position-\(UUID().uuidString)",
            useAnchoredCollectionView: true
        )
        self.host = host
        host.loadViewIfNeeded()
        host.view.frame = windowed.window.bounds

        collectionView.removeFromSuperview()
        collectionView.frame = host.view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.accessibilityIdentifier = "chat.timeline"
        collectionView.delegate = coordinator
        host.view.addSubview(collectionView)

        sourceView.frame = CGRect(x: 8, y: 8, width: 44, height: 44)
        host.view.addSubview(sourceView)
        windowed.window.rootViewController = host
        windowed.window.makeKeyAndVisible()

        let configuration = makeTimelineConfiguration(
            items: resolvedItems,
            fullTimelineItemIDs: self.fullTimelineItemIDs,
            isBusy: false,
            sessionId: windowed.sessionId,
            reducer: windowed.reducer,
            toolOutputStore: windowed.toolOutputStore,
            toolArgsStore: windowed.toolArgsStore,
            toolSegmentStore: windowed.toolSegmentStore,
            connection: windowed.connection,
            scrollController: windowed.scrollController,
            audioPlayer: windowed.audioPlayer
        )
        coordinator.apply(configuration: configuration, to: collectionView)
        settleTimelineLayout(collectionView, passes: 4)
    }

    func exerciseUpThenDownAndCaptureMidHistoryAnchor() throws -> ReadingAnchor {
        let lastIndex = coordinator.currentIDs.count - 1
        collectionView.scrollToItem(
            at: IndexPath(item: lastIndex, section: 0),
            at: .bottom,
            animated: false
        )
        settleTimelineLayout(collectionView, passes: 2)

        // Match the reported interaction sequence: scroll away from the tail,
        // reverse direction, then stop at a deliberate detached reading point.
        collectionView.scrollToItem(
            at: IndexPath(item: 16, section: 0),
            at: .top,
            animated: false
        )
        settleTimelineLayout(collectionView, passes: 2)
        scrollController.detachFromBottomForUserScroll()
        collectionView.scrollToItem(
            at: IndexPath(item: 27, section: 0),
            at: .top,
            animated: false
        )
        settleTimelineLayout(collectionView, passes: 3)
        coordinator.updateScrollState(collectionView)
        scrollController.detachFromBottomForUserScroll()

        let visible = collectionView.indexPathsForVisibleItems.sorted { lhs, rhs in
            let lhsY = collectionView.layoutAttributesForItem(at: lhs)?.frame.minY ?? .greatestFiniteMagnitude
            let rhsY = collectionView.layoutAttributesForItem(at: rhs)?.frame.minY ?? .greatestFiniteMagnitude
            return lhsY < rhsY
        }
        let indexPath = try #require(visible.first)
        let attributes = try #require(collectionView.layoutAttributesForItem(at: indexPath))
        let itemID = coordinator.currentIDs[indexPath.item]
        let viewportRelativeY = attributes.frame.minY - collectionView.contentOffset.y

        #expect(!scrollController.isCurrentlyNearBottom)
        #expect(indexPath.item > 0 && indexPath.item < lastIndex)
        return ReadingAnchor(itemID: itemID, viewportRelativeY: viewportRelativeY)
    }

    func prepareAttachedTail() {
        let lastIndex = coordinator.currentIDs.count - 1
        collectionView.scrollToItem(
            at: IndexPath(item: lastIndex, section: 0),
            at: .bottom,
            animated: false
        )
        settleTimelineLayout(collectionView, passes: 3)
        scrollController.updateNearBottom(true)
    }

    func remountTimelineWhilePreviewIsOpen(
        items replacementItems: [ChatItem]? = nil,
        fullTimelineItemIDs replacementFullTimelineItemIDs: [String]? = nil
    ) -> (
        collectionView: UICollectionView,
        coordinator: ChatTimelineController
    ) {
        let replacement = AnchoredCollectionView(
            frame: host.view.bounds,
            collectionViewLayout: ChatTimelineController.makeTestLayout()
        )
        replacement.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        replacement.accessibilityIdentifier = "chat.timeline"

        let replacementCoordinator = ChatTimelineController()
        replacementCoordinator.configureDataSource(collectionView: replacement)
        replacement.delegate = replacementCoordinator
        host.view.insertSubview(replacement, belowSubview: sourceView)
        collectionView.removeFromSuperview()

        let configuration = makeTimelineConfiguration(
            items: replacementItems ?? items,
            fullTimelineItemIDs: replacementFullTimelineItemIDs ?? fullTimelineItemIDs,
            isBusy: false,
            sessionId: windowed.sessionId,
            reducer: windowed.reducer,
            toolOutputStore: windowed.toolOutputStore,
            toolArgsStore: windowed.toolArgsStore,
            toolSegmentStore: windowed.toolSegmentStore,
            connection: windowed.connection,
            scrollController: windowed.scrollController,
            audioPlayer: windowed.audioPlayer
        )
        replacementCoordinator.apply(configuration: configuration, to: replacement)
        replacement.layoutIfNeeded()
        return (replacement, replacementCoordinator)
    }

    func waitForPreviewPresentation() async -> Bool {
        let presented = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            guard let presented = self.host.presentedViewController else { return false }
            return presented.viewIfLoaded?.window != nil
                && presented.transitionCoordinator == nil
        }
        await Task.yield()
        return presented
    }

    func assertReadingAnchorWithoutDrivingLayout(_ anchor: ReadingAnchor, phase: String) {
        guard let index = coordinator.currentIDs.firstIndex(of: anchor.itemID),
              let attributes = collectionView.layoutAttributesForItem(
                at: IndexPath(item: index, section: 0)
              ) else {
            Issue.record("Stable timeline item \(anchor.itemID) disappeared during image preview \(phase)")
            return
        }

        let actualY = attributes.frame.minY - collectionView.contentOffset.y
        #expect(
            abs(actualY - anchor.viewportRelativeY) <= 1,
            "Image preview \(phase) moved \(anchor.itemID) from viewport y=\(anchor.viewportRelativeY) to y=\(actualY)"
        )
        #expect(!scrollController.isCurrentlyNearBottom)
    }

    func assertAttachedToTailWithoutDrivingLayout(phase: String) {
        let insets = collectionView.adjustedContentInset
        let maxOffsetY = max(
            -insets.top,
            collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
        )
        #expect(scrollController.isCurrentlyNearBottom)
        #expect(
            abs(collectionView.contentOffset.y - maxOffsetY) <= 1,
            "Image preview \(phase) moved the live tail from y=\(maxOffsetY) to y=\(collectionView.contentOffset.y)"
        )
    }

    func waitForPreviewDismissal() async -> Bool {
        let dismissed = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            self.host.presentedViewController == nil
        }
        await Task.yield()
        await Task.yield()
        return dismissed
    }

    func assertReadingAnchor(
        _ anchor: ReadingAnchor,
        collectionView: UICollectionView? = nil,
        coordinator: ChatTimelineController? = nil
    ) {
        let targetCollectionView = collectionView ?? self.collectionView
        let targetCoordinator = coordinator ?? self.coordinator
        settleTimelineLayout(targetCollectionView, passes: 4)
        guard let index = targetCoordinator.currentIDs.firstIndex(of: anchor.itemID),
              let attributes = targetCollectionView.layoutAttributesForItem(
                at: IndexPath(item: index, section: 0)
              ) else {
            Issue.record("Stable timeline item \(anchor.itemID) disappeared after image preview dismissal")
            return
        }

        let actualY = attributes.frame.minY - targetCollectionView.contentOffset.y
        #expect(
            abs(actualY - anchor.viewportRelativeY) <= 1,
            "Image return moved \(anchor.itemID) from viewport y=\(anchor.viewportRelativeY) to y=\(actualY)"
        )
        #expect(!scrollController.isCurrentlyNearBottom, "Detached image return must not attach to the live tail")
    }

    func assertAttachedToTail() {
        settleTimelineLayout(collectionView, passes: 4)
        let insets = collectionView.adjustedContentInset
        let maxOffsetY = max(
            -insets.top,
            collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
        )
        #expect(scrollController.isCurrentlyNearBottom)
        #expect(abs(collectionView.contentOffset.y - maxOffsetY) <= 1)
    }

    func teardown() {
        host.dismiss(animated: false)
        windowed.window.isHidden = true
        windowed.window.rootViewController = nil
    }
}

@MainActor
private final class RejectingImagePreviewHostController: UIViewController {
    private(set) var rejectedController: UIViewController?

    override func present(
        _ viewControllerToPresent: UIViewController,
        animated flag: Bool,
        completion: (() -> Void)? = nil
    ) {
        rejectedController = viewControllerToPresent
    }
}

private func makeImagePreviewTimelineItems(prefix: String, count: Int) -> [ChatItem] {
    (0..<count).map { index in
        ChatItem.assistantMessage(
            id: "\(prefix)-\(index)",
            text: Array(
                repeating: "Stable assistant history row \(index) with deterministic wrapped text.",
                count: 4
            ).joined(separator: "\n"),
            timestamp: Date(timeIntervalSince1970: TimeInterval(index))
        )
    }
}

@MainActor
private func userMessageTextView(in view: UserTimelineRowContentView) -> UITextView? {
    Mirror(reflecting: view).children.first { $0.label == "messageTextView" }?.value as? UITextView
}

@MainActor
private func userMessageBubbleContainer(in view: UserTimelineRowContentView) -> UIView? {
    Mirror(reflecting: view).children.first { $0.label == "bubbleContainer" }?.value as? UIView
}

/// Full theme JSON for speaker-chrome tests; only the user tokens vary.
private func makeSpeakerTheme(
    name: String,
    userMessageBg: String,
    userMessageAccent: String?
) -> RemoteTheme {
    RemoteTheme(
        name: name,
        colorScheme: "dark",
        colors: RemoteThemeColors(
            bg: "#1a1b26", bgDark: "#16161e", bgHighlight: "#292e42",
            fg: "#c0caf5", fgDim: "#565f89", comment: "#565f89",
            blue: "#7aa2f7", cyan: "#7dcfff", green: "#9ece6a",
            orange: "#ff9e64", purple: "#bb9af7", red: "#f7768e",
            yellow: "#e0af68", thinkingText: "#565f89",
            userMessageBg: userMessageBg, userMessageText: "#f8f8f2",
            userMessageAccent: userMessageAccent,
            toolPendingBg: "#292e42", toolSuccessBg: "#1e3a2e",
            toolErrorBg: "#3a1e1e", toolTitle: "#c0caf5", toolOutput: "#565f89",
            mdHeading: "#7aa2f7", mdLink: "#7dcfff", mdLinkUrl: "#565f89",
            mdCode: "#7dcfff", mdCodeBlock: "#9ece6a",
            mdCodeBlockBorder: "#292e42", mdQuote: "#565f89",
            mdQuoteBorder: "#292e42", mdHr: "#292e42",
            mdListBullet: "#ff9e64",
            toolDiffAdded: "#9ece6a", toolDiffRemoved: "#f7768e",
            toolDiffContext: "#565f89",
            syntaxComment: "#565f89", syntaxKeyword: "#bb9af7",
            syntaxFunction: "#7aa2f7", syntaxVariable: "#c0caf5",
            syntaxString: "#9ece6a", syntaxNumber: "#ff9e64",
            syntaxType: "#7dcfff", syntaxOperator: "#c0caf5",
            syntaxPunctuation: "#565f89",
            thinkingOff: "#292e42", thinkingMinimal: "#565f89",
            thinkingLow: "#7aa2f7", thinkingMedium: "#7dcfff",
            thinkingHigh: "#bb9af7", thinkingXhigh: "#f7768e"
        )
    )
}

/// Renders `view` at 1x and returns the color at `point` (view coordinates).
@MainActor
private func renderedPixel(of view: UIView, at point: CGPoint) -> UIColor? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
        view.layer.render(in: context.cgContext)
    }
    guard let cgImage = image.cgImage else { return nil }
    var rgba = [UInt8](repeating: 0, count: 4)
    let drewPixel = rgba.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: testUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        // Shift the image so the requested pixel lands on the 1x1 canvas.
        let flippedY = CGFloat(cgImage.height) - point.y - 1
        context.draw(
            cgImage,
            in: CGRect(
                x: -floor(point.x),
                y: -floor(flippedY),
                width: CGFloat(cgImage.width),
                height: CGFloat(cgImage.height)
            )
        )
        return true
    }
    guard drewPixel else { return nil }
    return UIColor(
        red: CGFloat(rgba[0]) / 255,
        green: CGFloat(rgba[1]) / 255,
        blue: CGFloat(rgba[2]) / 255,
        alpha: CGFloat(rgba[3]) / 255
    )
}

@MainActor
private func userMessageYouCaption(in view: UserTimelineRowContentView) -> UILabel? {
    Mirror(reflecting: view).children.first { $0.label == "youCaption" }?.value as? UILabel
}

@MainActor
private func userMessageIconLabel(in view: UserTimelineRowContentView) -> UILabel? {
    Mirror(reflecting: view).children.first { $0.label == "iconLabel" }?.value as? UILabel
}

private actor StoredAttachmentFetchCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }

    func value() -> Int { count }
}

private func firstSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
    if let typed = root as? T {
        return typed
    }

    for child in root.subviews {
        if let typed = firstSubview(ofType: type, in: child) {
            return typed
        }
    }

    return nil
}

@MainActor
private func allSubviews<T: UIView>(ofType type: T.Type, in root: UIView) -> [T] {
    var matches: [T] = []
    if let typed = root as? T {
        matches.append(typed)
    }

    for child in root.subviews {
        matches.append(contentsOf: allSubviews(ofType: type, in: child))
    }

    return matches
}

@MainActor
private func firstSubview(withAccessibilityIdentifier identifier: String, in root: UIView) -> UIView? {
    if root.accessibilityIdentifier == identifier {
        return root
    }

    for child in root.subviews {
        if let match = firstSubview(withAccessibilityIdentifier: identifier, in: child) {
            return match
        }
    }

    return nil
}

@MainActor
private func allLabelTexts(in root: UIView) -> [String] {
    var texts: [String] = []
    if let label = root as? UILabel, let text = label.text {
        texts.append(text)
    }

    for child in root.subviews {
        texts.append(contentsOf: allLabelTexts(in: child))
    }

    return texts
}

@MainActor
private func hasConstraint(
    in constraints: [NSLayoutConstraint],
    between firstItem: AnyObject,
    attribute firstAttribute: NSLayoutConstraint.Attribute,
    and secondItem: AnyObject,
    attribute secondAttribute: NSLayoutConstraint.Attribute
) -> Bool {
    for constraint in constraints where constraint.isActive && constraint.relation == .equal {
        let directMatch =
            (constraint.firstItem as AnyObject?) === firstItem &&
            constraint.firstAttribute == firstAttribute &&
            (constraint.secondItem as AnyObject?) === secondItem &&
            constraint.secondAttribute == secondAttribute

        let inverseMatch =
            (constraint.firstItem as AnyObject?) === secondItem &&
            constraint.firstAttribute == secondAttribute &&
            (constraint.secondItem as AnyObject?) === firstItem &&
            constraint.secondAttribute == firstAttribute

        if directMatch || inverseMatch {
            return true
        }
    }

    return false
}

@MainActor
private func color(_ lhs: UIColor?, approximatelyEquals rhs: UIColor, tolerance: CGFloat = 0.01) -> Bool {
    guard let lhs else { return false }

    var lr: CGFloat = 0
    var lg: CGFloat = 0
    var lb: CGFloat = 0
    var la: CGFloat = 0
    var rr: CGFloat = 0
    var rg: CGFloat = 0
    var rb: CGFloat = 0
    var ra: CGFloat = 0

    guard lhs.getRed(&lr, green: &lg, blue: &lb, alpha: &la),
          rhs.getRed(&rr, green: &rg, blue: &rb, alpha: &ra) else {
        return lhs.cgColor == rhs.cgColor
    }

    return abs(lr - rr) <= tolerance &&
        abs(lg - rg) <= tolerance &&
        abs(lb - rb) <= tolerance &&
        abs(la - ra) <= tolerance
}

/// The commit viewer as chat presents it, scoped to the chat's connection.
@MainActor
private func makeTimelineCommitHostController(
    connection: ServerConnection,
    composerDraftStore: ComposerDraftStore? = nil,
    root: AppRootEnvironment? = nil
) -> RouterNavigationController {
    // As `ChatTimelineDestinationPresenter` presents it: `.inNavigation()`.
    let viewer = ChatTimelineDestinationPresenter.commitViewer(
        workspaceId: "ws-test",
        sha: "0486bc75",
        reviewCommentSelectionScope: nil,
        connection: connection
    )
    let navigation = RouterNavigationController(rootViewController: viewer)
    navigation.traitOverrides.appRootEnvironment = root ?? makeTestAppRoot(composerDraftStore: composerDraftStore)
    return navigation
}

/// Opens `destination` as the viewer's New Session does, once it is in its window.
@MainActor
private func openCommitDestination(_ destination: QuickActionSessionNavDestination, in host: RouterNavigationController) throws {
    let viewer = try #require(host.viewControllers.first as? CommitDetailViewController)
    viewer.openQuickActionSession(destination)
}

@MainActor
private func composerInputText(in root: UIView) -> String? {
    guard let input = firstSubview(withAccessibilityIdentifier: "chat.input", in: root) else {
        return nil
    }
    if let textView = input as? UITextView {
        return textView.text
    }
    if let textField = input as? UITextField {
        return textField.text
    }
    return input.accessibilityValue
}
