import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("ThinkingTimelineRowContentView")
struct ThinkingRowContentViewTests {
    @Test(arguments: [
        "See [App Store Connect](https://appstoreconnect.apple.com/business)",
        "See https://appstoreconnect.apple.com/business",
    ])
    func doneWebLinksAreInteractiveWithoutOwningVerticalPans(source: String) throws {
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true, previewText: source
        ))
        _ = fittedTimelineSize(for: view, width: 360)
        let textView = try #require(privateTextLabel(in: view))
        let scrollView = try #require(privateScrollView(in: view))
        var hasLink = false
        textView.attributedText.enumerateAttribute(.link, in: NSRange(location: 0, length: textView.attributedText.length)) { value, _, _ in
            if value != nil { hasLink = true }
        }
        #expect(hasLink || textView.dataDetectorTypes.contains(.link), "Bare URLs need the assistant's link detector if Foundation omits NSLink")
        #expect(textView.isSelectable, "UIKit requires selectable text for link taps")
        #expect(scrollView.isUserInteractionEnabled, "The link's ancestor must allow touches")
        #expect(!scrollView.isScrollEnabled)
        #expect(!textView.isScrollEnabled)
        #expect(!textView.gestureRecognizerShouldBegin(textView.panGestureRecognizer))
    }

    @Test(arguments: ["http://example.com/thinking", "https://example.com/thinking"])
    func doneWebLinkActionDeliversToTheOpener(urlString: String) throws {
        let url = testUnwrap(URL(string: urlString))
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true, previewText: "See [details](\(urlString))"
        ))
        let textView = try #require(privateTextLabel(in: view))
        #expect(textView.delegate === view.textLinkDelegate)
        #expect(view.textLinkDelegate.responds(to: NSSelectorFromString("textView:primaryActionForTextItem:defaultAction:")))
        #expect(view.textLinkDelegate.responds(to: NSSelectorFromString("textView:menuConfigurationForTextItem:defaultMenu:")))
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        defer { window.isHidden = true }
        window.addSubview(view)
        try expectContentWebLink(url, recorder: recorder) { defaultAction in
            view.textLinkDelegate.primaryAction(for: url, from: textView, defaultAction: defaultAction)
        }
    }

    @Test(arguments: ["mailto:thinking@example.com", "custom-thinking://item", "oppi://session/thinking"])
    func nonWebLinkActionKeepsSystemDefault(urlString: String) throws {
        let url = testUnwrap(URL(string: urlString))
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true, previewText: "[Contact](\(urlString))"
        ))
        let textView = try #require(privateTextLabel(in: view))
        let defaultAction = UIAction { _ in }
        #expect(view.textLinkDelegate.primaryAction(for: url, from: textView, defaultAction: defaultAction) === defaultAction)
    }

    @Test func streamingOverflowKeepsInnerScrollDisabledAndAutoFollowsTail() throws {
        // Establish bounds first (mirrors real collection view lifecycle where
        // cells have valid frames before apply() runs on content updates).
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false, previewText: "seed"
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        // Now grow to overflow — apply() drives followTail synchronously.
        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: Array(repeating: "streaming thought line", count: 300).joined(separator: "\n"),
        )

        let scrollView = try #require(privateScrollView(in: view))
        #expect(!scrollView.isScrollEnabled)
        #expect(!scrollView.isUserInteractionEnabled)
        #expect(scrollView.contentOffset.y > 0, "Streaming overflow should tail-follow inside capped bubble")
    }

    @Test func streamingOverflowRespectsConfiguredBubbleCap() throws {
        let text = Array(repeating: "streaming thought line", count: 300).joined(separator: "\n")

        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: text,
            maxBubbleHeight: ThinkingRowHeightPolicy.defaultMaxBubbleHeight
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        let bubbleHeight = try #require(privateBubbleHeightConstraintConstant(in: view))

        #expect(bubbleHeight == ThinkingRowHeightPolicy.defaultMaxBubbleHeight)
    }

    @Test func thinkingRowDoesNotInstallFloatingFullScreenButton() {
        let overflowConfig = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: Array(repeating: "reasoning", count: 320).joined(separator: "\n")
        )
        let shortConfig = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Short thought",
        )

        let overflowView = ThinkingTimelineRowContentView(configuration: overflowConfig)
        _ = fittedTimelineSize(for: overflowView, width: 360)

        let shortView = ThinkingTimelineRowContentView(configuration: shortConfig)
        _ = fittedTimelineSize(for: shortView, width: 360)

        #expect(fullScreenButton(in: overflowView) == nil)
        #expect(fullScreenButton(in: shortView) == nil)
    }

    @Test func overflowContextMenuIncludesOpenFullScreenAndCopy() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: Array(repeating: "line", count: 320).joined(separator: "\n")
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        _ = try #require(privateBubbleView(in: view))
        let menu = try #require(view.contextMenuForTesting())

        #expect(timelineActionTitles(in: menu) == ["Open Full Screen", "Copy"])
    }

    @Test func overflowRegistersPinchAndDoubleTapGesturesButNoSingleTapActivation() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: Array(repeating: "line", count: 320).joined(separator: "\n")
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let bubbleView = try #require(privateBubbleView(in: view))
        let recognizers = bubbleView.gestureRecognizers ?? []
        let hasPinch = recognizers.contains { $0 is UIPinchGestureRecognizer }
        let hasDoubleTap = recognizers.contains {
            guard let tap = $0 as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 2
        }
        let hasSingleTap = recognizers.contains {
            guard let tap = $0 as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 1
        }

        #expect(hasPinch)
        #expect(hasDoubleTap)
        #expect(!hasSingleTap)
    }

    @Test func selectedTextEditMenuPrependsCommentAction() throws {
        let router = ReviewCommentSelectionRouter { _ in }
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = router
        interactionCtx.sessionId = "session-1"
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Alpha beta gamma",
            interactionContext: interactionCtx
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        let copyAction = UIAction(title: "Copy") { _ in }
        let menu = try #require(view.textLinkDelegate.textView(
            label,
            editMenuForTextIn: NSRange(location: 0, length: 5),
            suggestedActions: [copyAction]
        ))

        let commentAction = try #require(menu.children.first as? UIAction)
        #expect(commentAction.title == "Comment")
        let copyMenuAction = try #require(menu.children.dropFirst().first as? UIAction)
        #expect(copyMenuAction.title == "Copy")
    }

    @Test func customSourceLabelUpdatesAccessibilityWithoutVisibleHeader() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Analyzing the next step",
            sourceLabel: "Private reasoning"
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        #expect(label.text == "Analyzing the next step")
        #expect(label.accessibilityLabel == "Private reasoning: Analyzing the next step")
        #expect(fullScreenButton(in: view) == nil)
    }

    @Test func selectedTextModeKeepsOverflowFullScreenGesturesAndDisablesInlineSelection() throws {
        let router = ReviewCommentSelectionRouter { _ in }
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = router
        interactionCtx.sessionId = "session-1"
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: Array(repeating: "line", count: 320).joined(separator: "\n"),
            interactionContext: interactionCtx
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let recognizers = timelineAllGestureRecognizers(in: view)
        let pinchGesture = try #require(recognizers.first { $0 is UIPinchGestureRecognizer })
        let doubleTapGesture = try #require(recognizers.first {
            guard let tap = $0 as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 2
        })

        #expect(pinchGesture.isEnabled)
        #expect(doubleTapGesture.isEnabled)

        let scrollView = try #require(privateScrollView(in: view))
        #expect(!scrollView.isUserInteractionEnabled)

        let label = try #require(privateTextLabel(in: view))
        #expect(!label.isSelectable)
        #expect(fullScreenButton(in: view) == nil)
    }

    @Test func selectedTextModeAllowsInlineSelectionWhenThinkingFitsBubble() throws {
        let router = ReviewCommentSelectionRouter { _ in }
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = router
        interactionCtx.sessionId = "session-1"
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Short thought",
            interactionContext: interactionCtx
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        #expect(label.isSelectable)

        let recognizers = timelineAllGestureRecognizers(in: view)
        let pinchGesture = try #require(recognizers.first { $0 is UIPinchGestureRecognizer })
        let doubleTapGesture = try #require(recognizers.first {
            guard let tap = $0 as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 2
        })

        #expect(!pinchGesture.isEnabled)
        #expect(!doubleTapGesture.isEnabled)
    }

    // MARK: - Streaming plain text optimization

    @Test func streamingPreservesRawMarkdownSyntax() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Thinking about **bold** and `code`",
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        // Streaming skips markdown parsing, so raw ** and ` survive in the label.
        #expect(
            label.text?.contains("**bold**") == true,
            "Streaming should preserve raw markdown syntax (no parsing)"
        )
    }

    @Test func doneStripsMarkdownSyntax() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Thinking about **bold** and `code`"
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        // Done state parses markdown, so ** is stripped and "bold" rendered with font traits.
        #expect(
            label.text?.contains("**bold**") != true,
            "Done state should parse markdown (no raw ** in text)"
        )
    }

    @Test func renderSignatureSkipsRedundantStreamingUpdate() throws {
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Initial thought",
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        let firstText = label.text

        let sig1 = try #require(privateRenderSignature(in: view))
        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Initial thought",
        )
        let sig2 = try #require(privateRenderSignature(in: view))
        #expect(sig1 == sig2, "Render signature should not change for identical content")
        #expect(label.text == firstText)
    }

    @Test func renderSignatureChangesWhenTextGrows() throws {
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Short",
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        let sig1 = try #require(privateRenderSignature(in: view))

        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Short thought that grew longer",
        )
        let sig2 = try #require(privateRenderSignature(in: view))
        #expect(sig1 != sig2, "Render signature should change when text changes")
    }

    @Test func unchangedDoneTextUpdatesColorWhenThemeChanges() throws {
        let originalThemeID = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalThemeID) }

        let configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Same reasoning text"
        )

        ThemeRuntimeState.setThemeID(.dark)
        let view = ThinkingTimelineRowContentView(configuration: configuration)
        _ = fittedTimelineSize(for: view, width: 360)
        let label = try #require(privateTextLabel(in: view))
        let darkColor = try #require(foregroundColor(in: label))

        ThemeRuntimeState.setThemeID(.light)
        view.configuration = configuration
        let lightColor = try #require(foregroundColor(in: label))

        #expect(darkColor == ThemePalettes.dark.fg.withAlphaComponent(0.94))
        #expect(lightColor == ThemePalettes.light.fg.withAlphaComponent(0.94))
        #expect(darkColor != lightColor)
    }

    @Test func transitionFromStreamingToDoneRendersMarkdown() throws {
        let text = "Thinking about **bold** patterns"
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: text,
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        #expect(
            label.text?.contains("**bold**") == true,
            "Streaming should preserve raw markdown"
        )

        // Transition to done — markdown parsed, ** stripped.
        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: text
        )
        _ = fittedTimelineSize(for: view, width: 360)
        #expect(
            label.text?.contains("**bold**") != true,
            "Done transition should parse markdown"
        )
    }

    @Test func streamingLargeTextSkipsMarkdownParsing() throws {
        // 200 lines — representative of a mid-stream thinking burst.
        // The key assertion: raw markdown survives (no parsing happened).
        let longText = (0..<200).map { "Line \($0): thinking about **patterns** and `design`" }.joined(separator: "\n")
        let config = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: longText,
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        #expect(
            label.text?.contains("**patterns**") == true,
            "Large streaming text must skip markdown parsing"
        )
    }

    @Test func largeCompletedThinkingRendersOnlyBoundedHeadAndOpensFullSource() throws {
        let source = "HEAD_SENTINEL\n"
            + String(repeating: "completed reasoning line\n", count: 6_000)
            + "TAIL_SENTINEL"
        var opened: ChatReaderPayload?
        var configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: source,
        )
        configuration.openFullScreen = { opened = $0 }
        let view = ThinkingTimelineRowContentView(configuration: configuration)
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        let rendered = try #require(label.text)
        #expect(rendered.contains("HEAD_SENTINEL"))
        #expect(!rendered.contains("TAIL_SENTINEL"))
        #expect(rendered.utf8.count <= ThinkingTimelineRowContentView.renderWindowUTF8ByteLimit)
        #expect(view.copyableText?.hasSuffix("TAIL_SENTINEL") == true)

        view.showFullScreen()
        let payload = try #require(opened)
        guard case .document(let readerContent, _) = payload.kind,
              case .thinking(let fullSource, let stream) = readerContent else {
            Issue.record("Expected full-screen thinking payload")
            return
        }
        #expect(fullSource == source)
        // Outside a timeline a standalone row has no live trace: the timeline
        // owns and feeds it (`ChatTimelineReaderTraces`).
        #expect(stream == nil)
    }

    @Test func largeStreamingThinkingRendersOnlyBoundedTail() throws {
        let source = "HEAD_SENTINEL\n"
            + String(repeating: "streaming reasoning line\n", count: 6_000)
            + "TAIL_SENTINEL"
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: source,
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        let label = try #require(privateTextLabel(in: view))
        let rendered = try #require(label.text)
        #expect(!rendered.contains("HEAD_SENTINEL"))
        #expect(rendered.contains("TAIL_SENTINEL"))
        #expect(rendered.utf8.count <= ThinkingTimelineRowContentView.renderWindowUTF8ByteLimit)
        #expect(view.copyableText?.hasPrefix("HEAD_SENTINEL") == true)
        #expect(view.contentIsTruncated)
        #expect(view.isShowingTailForTesting, "An initially large live row must open on its newest lines")
    }

    @Test func initialStreamingTailWaitsForNonzeroViewportHeight() {
        let source = String(repeating: "streaming reasoning line\n", count: 6_000) + "TAIL_SENTINEL"
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: source,
        ))

        view.frame = CGRect(x: 0, y: 0, width: 360, height: 0)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        #expect(privateNeedsStreamingTailFollow(in: view) == true)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: ThinkingRowHeightPolicy.defaultMaxBubbleHeight)
        for _ in 0..<2 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }

        #expect(view.contentIsTruncated)
        #expect(view.isShowingTailForTesting, "Tail follow must remain pending until the viewport has height")
    }

    @Test func completionSwitchesBoundedTailToBoundedHead() throws {
        let source = "HEAD_SENTINEL\n"
            + String(repeating: "reasoning line\n", count: 6_000)
            + "TAIL_SENTINEL"
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: source,
        ))
        _ = fittedTimelineSize(for: view, width: 360)
        let label = try #require(privateTextLabel(in: view))
        #expect(label.text?.contains("TAIL_SENTINEL") == true)
        #expect(label.text?.contains("HEAD_SENTINEL") == false)

        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: source,
        )
        _ = fittedTimelineSize(for: view, width: 360)

        #expect(label.text?.contains("HEAD_SENTINEL") == true)
        #expect(label.text?.contains("TAIL_SENTINEL") == false)
        #expect(view.copyableText == source)
    }

    @Test func boundedWindowKeepsUnicodeValid() throws {
        let source = "HEAD_SENTINEL\n"
            + String(repeating: "👩🏽‍💻思考", count: 2_000)
            + "\nTAIL_SENTINEL"
        let completed = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: source,
        ))
        let streaming = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: source,
        ))
        _ = fittedTimelineSize(for: completed, width: 360)
        _ = fittedTimelineSize(for: streaming, width: 360)

        let completedText = try #require(privateTextLabel(in: completed)?.text)
        let streamingText = try #require(privateTextLabel(in: streaming)?.text)
        #expect(!completedText.contains("�"))
        #expect(!streamingText.contains("�"))
        #expect(completedText.utf8.count <= ThinkingTimelineRowContentView.renderWindowUTF8ByteLimit)
        #expect(streamingText.utf8.count <= ThinkingTimelineRowContentView.renderWindowUTF8ByteLimit)
        #expect(streamingText.contains("TAIL_SENTINEL"))
    }

    @Test func omittedSourceStillOffersFullScreenWhenRenderedWindowFits() throws {
        let source = String(repeating: "bounded reasoning line\n", count: 2_000)
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: source,
            maxBubbleHeight: 100_000
        ))
        _ = fittedTimelineSize(for: view, width: 360)

        #expect(!view.contentIsTruncated)
        #expect(view.contextMenuForTesting() != nil)
    }

    @Test func repeatedFittingReusesBoundedTextMeasurement() {
        let source = String(repeating: "reasoning line\n", count: 6_000)
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: source,
        ))

        _ = fittedTimelineSize(for: view, width: 360)
        let firstPassCount = view.measurementPassCountForTesting
        _ = fittedTimelineSize(for: view, width: 360)
        view.layoutIfNeeded()
        _ = fittedTimelineSize(for: view, width: 360)
        #expect(view.measurementPassCountForTesting == firstPassCount)

        _ = fittedTimelineSize(for: view, width: 320)
        #expect(view.measurementPassCountForTesting == firstPassCount + 1)
    }

    /// One reused row streams through paragraphs, a long unbroken paragraph (no
    /// paragraph starts in the tail budget) and paragraphs again (a short tail
    /// that must fall back), so a tick never inherits the previous mode's text.
    @Test func liveStreamKeepsTheBoundedTailLinesAcrossTicks() throws {
        let width: CGFloat = 756
        let source = liveTailCorpus("prose", bytes: 5_000) + "\n"
            + liveTailCorpus("unbroken", bytes: 3_000) + "\n"
            + liveTailCorpus("prose", bytes: 2_000)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        window.isHidden = false
        defer { hideTestWindow(window) }
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: false, previewText: ""
        ))
        mountTimelineRow(view, in: window)

        var end = source.startIndex
        while end < source.endIndex {
            end = source.index(end, offsetBy: 400, limitedBy: source.endIndex) ?? source.endIndex
            let text = String(source[..<end])
            view.configuration = ThinkingTimelineRowConfiguration(isDone: false, previewText: text)
            _ = view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            window.layoutIfNeeded()
            try expectLiveBubbleShowsBoundedTailLines(view, source: text, "\(text.utf8.count)B")
        }
    }

    @Test(arguments: [CGFloat(300), 360, 756, 1_000])
    func liveBubbleShowsTheBoundedTailLinesAtEveryLength(width: CGFloat) throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        window.isHidden = false
        defer { hideTestWindow(window) }
        for kind in ["prose", "unbroken", "nospace", "shortlines", "lastlines", "unicode"] {
            for length in [120, 1_500, 2_500, 4_200, 40_000] {
                let source = liveTailCorpus(kind, bytes: length)
                let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
                    isDone: false, previewText: String(source.dropLast(40))
                ))
                mountTimelineRow(view, in: window)
                view.configuration = ThinkingTimelineRowConfiguration(isDone: false, previewText: source)
                _ = view.systemLayoutSizeFitting(
                    CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                )
                window.layoutIfNeeded()
                try expectLiveBubbleShowsBoundedTailLines(view, source: source, "\(kind) \(length)B at \(width)pt")
                view.removeFromSuperview()
            }
        }
    }

    @Test func sameLengthEditInsideBoundedWindowRepaints() throws {
        let prefix = String(repeating: "x", count: 1_000)
        let suffix = String(repeating: "y", count: 6_000)
        let original = prefix + "AAAA" + suffix
        let updated = prefix + "BBBB" + suffix
        let view = ThinkingTimelineRowContentView(configuration: ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: original,
        ))
        _ = fittedTimelineSize(for: view, width: 360)
        #expect(privateTextLabel(in: view)?.text?.contains("AAAA") == true)

        view.configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: updated,
        )
        _ = fittedTimelineSize(for: view, width: 360)

        let rendered = try #require(privateTextLabel(in: view)?.text)
        #expect(!rendered.contains("AAAA"))
        #expect(rendered.contains("BBBB"))
    }
}

@MainActor
@Suite("User-content browser link routing")
struct UserContentBrowserLinkRoutingTests {
    @Test(arguments: ["https://example.com/user-content", "mailto:user@example.com"])
    func userMarkdownUsesBrowserRoutingOrSystemDefault(urlString: String) throws {
        let url = testUnwrap(URL(string: urlString))
        let context = TimelineInteractionContext()
        context.sessionId = "session-1"
        context.reviewCommentSelectionRouter = ReviewCommentSelectionRouter { _ in }
        let view = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "[Link](\(urlString))", images: [], canFork: false, onFork: nil,
            interactionContext: context
        ))
        let textView = try #require(timelineAllTextViews(in: view).first)
        #expect(textView.delegate === view.textLinkDelegate)
        #expect(textView.isSelectable)
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        defer { window.isHidden = true }
        window.addSubview(view)
        if url.scheme == "mailto" {
            let defaultAction = UIAction { _ in }
            #expect(
                view.textLinkDelegate.primaryAction(for: url, from: textView, defaultAction: defaultAction)
                    === defaultAction
            )
        } else {
            try expectContentWebLink(url, recorder: recorder) {
                view.textLinkDelegate.primaryAction(for: url, from: textView, defaultAction: $0)
            }
        }
    }

    @Test(arguments: [false, true])
    func fullScreenWebLinkFallsThroughUnhandledReaderIntercept(installed: Bool) throws {
        let url = testUnwrap(URL(string: "https://example.com/reader"))
        let body = makeReader()
        let textView = UITextView()
        body.addSubview(textView)
        var intercepted = false
        if installed {
            ChatReaderLinkIntercept.install({ request in
                #expect(request == .webLink(url))
                intercepted = true
                return false
            }, on: body)
        }
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        defer { window.isHidden = true }
        window.addSubview(body)
        try expectContentWebLink(url, recorder: recorder) {
            body.primaryAction(for: url, from: textView, defaultAction: $0)
        }
        #expect(intercepted == installed)
    }

    @Test func fullScreenHandledLinkDoesNotAlsoPostWebLink() throws {
        let url = testUnwrap(URL(string: "https://example.com/handled-reader"))
        let body = makeReader()
        let textView = UITextView()
        body.addSubview(textView)
        var intercepted = false
        ChatReaderLinkIntercept.install({ _ in intercepted = true; return true }, on: body)
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        defer { window.isHidden = true }
        window.addSubview(body)
        var defaultUsed = false
        let action = try #require(body.primaryAction(
            for: url, from: textView, defaultAction: UIAction { _ in defaultUsed = true }
        ))
        action.performWithSender(nil, target: nil)
        #expect(intercepted)
        #expect(recorder.requests.isEmpty)
        #expect(!defaultUsed)
    }

    @Test func fullScreenUnhandledMailtoKeepsSystemDefault() throws {
        let body = makeReader()
        let textView = UITextView()
        body.addSubview(textView)
        ChatReaderLinkIntercept.install({ _ in false }, on: body)
        let url = testUnwrap(URL(string: "mailto:reader@example.com"))
        var defaultUsed = false
        let action = try #require(body.primaryAction(
            for: url, from: textView, defaultAction: UIAction { _ in defaultUsed = true }
        ))
        action.performWithSender(nil, target: nil)
        #expect(defaultUsed)
    }

    @Test func assistantUnhandledExtensionWebLinkFallsBackToTheOpener() throws {
        let url = testUnwrap(URL(string: "https://example.com/extension-markdown"))
        let view = AssistantMarkdownContentView()
        view.apply(configuration: .make(
            content: "[Link](\(url.absoluteString))",
            isStreaming: false,
            themeID: .light
        ))
        let textView = try #require(timelineAllTextViews(in: view).first)
        var hostCalled = false
        view.linkOpenHandler = { _ in hostCalled = true; return false }
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        defer { window.isHidden = true }
        window.addSubview(view)
        try expectContentWebLink(url, recorder: recorder) {
            view.textLinkDelegate.primaryAction(for: url, from: textView, defaultAction: $0)
        }
        #expect(hostCalled)
    }

    private func makeReader() -> NativeFullScreenMarkdownBody {
        NativeFullScreenMarkdownBody(
            content: "[Link](https://example.com/reader)", palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil
        )
    }
}

@MainActor
private func expectContentWebLink(
    _ url: URL,
    recorder: TestOpenRequestRecorder,
    action: (UIAction) -> UIAction?
) throws {
    var defaultUsed = false
    let routed = try #require(action(UIAction { _ in defaultUsed = true }))
    routed.performWithSender(nil, target: nil)
    #expect(recorder.requests.last == .webLink(url))
    #expect(!defaultUsed)
}

@MainActor
private func privateScrollView(in view: ThinkingTimelineRowContentView) -> UIScrollView? {
    Mirror(reflecting: view).children.first { $0.label == "scrollView" }?.value as? UIScrollView
}

@MainActor
private func privateBubbleView(in view: ThinkingTimelineRowContentView) -> UIView? {
    Mirror(reflecting: view).children.first { $0.label == "bubbleView" }?.value as? UIView
}

@MainActor
private func privateTextLabel(in view: ThinkingTimelineRowContentView) -> UITextView? {
    Mirror(reflecting: view).children.first { $0.label == "textLabel" }?.value as? UITextView
}

/// Deterministic thinking-like text: paragraphs with indented items, one long
/// paragraph, an unbroken token, many short lines, or mixed scripts.
private func liveTailCorpus(_ kind: String, bytes: Int) -> String {
    var state: UInt64 = 42
    func next() -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % 1_000_000)
    }
    let words = ["the", "reasoning", "should", "consider", "a", "timeline", "row", "whose",
                 "bubble", "streams", "text", "and", "measurement", "of", "layout", "is",
                 "expensive", "when", "width", "grows", "TextKit", "fragment", "tail", "x"]
    var out = ""
    while out.utf8.count < bytes {
        switch kind {
        case "prose":
            if next() % 5 == 0 { out += "  - " }
            for _ in 0..<(1 + next() % 6) {
                out += (0..<(4 + next() % 14)).map { _ in words[next() % words.count] }.joined(separator: " ")
                out += ". "
            }
            out += next() % 3 == 0 ? "\n\n" : "\n"
        case "unbroken":
            out += words[next() % words.count] + " "
        case "nospace":
            out += "abcdefghij"
        case "shortlines":
            out += "step \(next() % 1_000)\n"
        case "lastlines":
            // A long paragraph, then a few short lines: the newest whole
            // paragraphs alone cannot fill the bubble.
            out += out.utf8.count < bytes - 40 ? words[next() % words.count] + " " : "\nlast step \(next() % 10)"
        default:
            out += "思考 👩🏽‍💻 cafe\u{301} " + words[next() % words.count]
            out += next() % 4 == 0 ? "\n\u{3000}indent\n" : " "
        }
    }
    var result = ""
    for character in out {
        guard result.utf8.count + character.utf8.count <= bytes else { break }
        result.append(character)
    }
    return result
}

@MainActor
private func mountTimelineRow(_ view: UIView, in window: UIWindow) {
    view.translatesAutoresizingMaskIntoConstraints = false
    window.addSubview(view)
    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: window.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: window.trailingAnchor),
        view.topAnchor.constraint(equalTo: window.topAnchor),
    ])
    window.layoutIfNeeded()
}

private struct LaidOutLine: Equatable, CustomStringConvertible {
    let text: String
    /// Distance from the line's bottom to the bottom of the whole text.
    let fromBottom: CGFloat
    var description: String { "\(fromBottom): \(text.debugDescription)" }
}

@MainActor
private func laidOutLines(of textView: UITextView) throws -> (lines: [(text: String, frame: CGRect)], bottom: CGFloat) {
    let layoutManager = try #require(textView.textLayoutManager)
    var lines: [(text: String, frame: CGRect)] = []
    layoutManager.enumerateTextLayoutFragments(
        from: layoutManager.documentRange.location,
        options: [.ensuresLayout]
    ) { fragment in
        let origin = fragment.layoutFragmentFrame.origin
        for line in fragment.textLineFragments {
            let text = (line.attributedString.string as NSString).substring(with: line.characterRange)
            lines.append((text, line.typographicBounds.offsetBy(dx: origin.x, dy: origin.y)))
        }
        return true
    }
    return (lines, lines.map(\.frame.maxY).max() ?? 0)
}

/// What the live bubble showed before rows rendered a shorter tail: the newest
/// whole characters of the trimmed source within the 4 KB render window.
@MainActor
private func boundedLiveWindow(_ source: String) -> String {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    var bytes = 0
    var start = trimmed.endIndex
    while start > trimmed.startIndex {
        let previous = trimmed.index(before: start)
        let size = trimmed[previous..<start].utf8.count
        guard bytes + size <= ThinkingTimelineRowContentView.renderWindowUTF8ByteLimit else { break }
        bytes += size
        start = previous
    }
    return String(trimmed[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The lines inside the live bubble's viewport, with their offsets from the
/// text bottom, must be the same lines the whole bounded window lays out at
/// that width; the bubble must be truncated exactly when that window overflows.
@MainActor
private func expectLiveBubbleShowsBoundedTailLines(
    _ view: ThinkingTimelineRowContentView,
    source: String,
    _ context: String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let label = try #require(privateTextLabel(in: view), sourceLocation: sourceLocation)
    let scrollView = try #require(privateScrollView(in: view), sourceLocation: sourceLocation)
    let viewport = scrollView.convert(scrollView.bounds, to: label)
    let shown = try laidOutLines(of: label)

    let reference = UITextView(frame: CGRect(x: 0, y: 0, width: label.bounds.width, height: 10))
    reference.font = .preferredFont(forTextStyle: .callout)
    reference.isEditable = false
    reference.isScrollEnabled = false
    reference.textContainerInset = .zero
    reference.textContainer.lineFragmentPadding = 0
    reference.textContainer.lineBreakMode = .byWordWrapping
    reference.text = boundedLiveWindow(source)
    reference.frame.size.height = reference.sizeThatFits(
        CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude)
    ).height
    view.window?.addSubview(reference)
    reference.layoutIfNeeded()
    defer { reference.removeFromSuperview() }
    let expected = try laidOutLines(of: reference)

    func visible(_ laidOut: (lines: [(text: String, frame: CGRect)], bottom: CGFloat), viewportFromBottom: ClosedRange<CGFloat>) -> [LaidOutLine] {
        laidOut.lines.compactMap { line in
            let top = laidOut.bottom - line.frame.minY
            let bottom = laidOut.bottom - line.frame.maxY
            guard top > viewportFromBottom.lowerBound, bottom < viewportFromBottom.upperBound else { return nil }
            return LaidOutLine(text: line.text, fromBottom: (bottom * 100).rounded() / 100)
        }
    }
    let window = (shown.bottom - viewport.maxY)...(shown.bottom - viewport.minY)
    let shownLines = visible(shown, viewportFromBottom: window)
    #expect(!shownLines.isEmpty, "\(context)", sourceLocation: sourceLocation)
    #expect(shownLines == visible(expected, viewportFromBottom: window), "\(context)", sourceLocation: sourceLocation)
    let referenceOverflows = ceil(expected.bottom) + 20 > ThinkingRowHeightPolicy.defaultMaxBubbleHeight
    #expect(view.contentIsTruncated == referenceOverflows, "\(context)", sourceLocation: sourceLocation)
    #expect(view.copyableText == source.trimmingCharacters(in: .whitespacesAndNewlines), sourceLocation: sourceLocation)
    #expect(
        label.accessibilityLabel == "Thinking: \(source.trimmingCharacters(in: .whitespacesAndNewlines))",
        sourceLocation: sourceLocation
    )
}

@MainActor
private func privateNeedsStreamingTailFollow(in view: ThinkingTimelineRowContentView) -> Bool? {
    Mirror(reflecting: view).children.first { $0.label == "needsStreamingTailFollow" }?.value as? Bool
}

@MainActor
private func privateRenderSignature(in view: ThinkingTimelineRowContentView) -> Int? {
    Mirror(reflecting: view).children.first { $0.label == "renderSignature" }?.value as? Int
}

@MainActor
private func foregroundColor(in textView: UITextView) -> UIColor? {
    guard let attributedText = textView.attributedText, attributedText.length > 0 else { return nil }
    return attributedText.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
}

@MainActor
private func privateBubbleHeightConstraintConstant(in view: ThinkingTimelineRowContentView) -> CGFloat? {
    (Mirror(reflecting: view).children.first { $0.label == "bubbleHeightConstraint" }?.value as? NSLayoutConstraint)?.constant
}

@MainActor
private func fullScreenButton(in view: ThinkingTimelineRowContentView) -> UIButton? {
    timelineAllViews(in: view)
        .compactMap { $0 as? UIButton }
        .first { $0.accessibilityIdentifier == "thinking.expand-full-screen" }
}

/// The full-screen reader's body choice follows the trace, not the item's
/// spinner flag: a live trace streams in place, a settled one reads as finished.
@MainActor
@Suite("FullScreenThinkingReader")
struct FullScreenThinkingReaderTests {
    @Test func liveTraceMountsTheStreamingBodyAndKeepsAppending() throws {
        let stream = ReaderTrace(ThinkingSnapshot(text: "plan the fix", isDone: false))
        let controller = try makeReader(content: .thinking(content: "plan the fix", trace: stream))

        let body = try #require(controller.installedBodyViewForTesting as? NativeFullScreenThinkingBody)
        #expect(body.debugTextViewForTesting.text == "plan the fix")

        stream.update(ThinkingSnapshot(text: "plan the fix, then the test", isDone: false))
        controller.view.layoutIfNeeded()

        #expect(controller.installedBodyViewForTesting === body, "A live trace keeps one body")
        #expect(body.debugTextViewForTesting.text == "plan the fix, then the test")
        #expect(body.debugFollowsTailForTesting, "A live trace follows its tail")
    }

    @Test func settledTraceReadsAsFinished() throws {
        let stream = ReaderTrace(ThinkingSnapshot(text: "plan the fix", isDone: true))
        let controller = try makeReader(content: .thinking(content: "plan the fix", trace: stream))

        #expect(!(controller.installedBodyViewForTesting is NativeFullScreenThinkingBody))
    }

    private func makeReader(content: FullScreenCodeContent) throws -> FullScreenCodeViewController {
        let controller = FullScreenCodeViewController(content: content)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        return controller
    }
}
