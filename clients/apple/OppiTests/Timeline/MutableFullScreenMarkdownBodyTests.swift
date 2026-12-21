import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Oppi

@Suite("Mutable full-screen Markdown body", .serialized)
@MainActor
struct MutableFullScreenMarkdownBodyTests {
    @Test("live Markdown routes through the assistant incremental renderer")
    func liveMarkdownUsesSharedIncrementalRenderer() throws {
        let source = "# Streaming\n\nA provisional tail"
        let stream = ReaderTrace(SourceSnapshot(
            text: source,
            filePath: "Draft.md",
            isDone: false,
            finalContent: .markdown(content: source, filePath: "Draft.md")
        ), isNews: SourceSnapshot.isNews)
        let controller = makeController(
            content: .liveSource(stream)
        )

        #expect(controller.installedBodyViewForTesting is NativeMutableFullScreenMarkdownBody)
        #expect(timelineFirstView(ofType: AssistantMarkdownContentView.self, in: controller.view) != nil)
        #expect(timelineFirstView(ofType: UICollectionView.self, in: controller.view) == nil)
    }

    @Test("thinking stays in one plain text view while its trace is live")
    func thinkingStaysPlainText() throws {
        let stream = ReaderTrace(ThinkingSnapshot(text: "**Considering** the first option", isDone: false))
        let controller = makeController(
            content: .thinking(content: stream.snapshot.text, trace: stream)
        )

        let body = try #require(controller.installedBodyViewForTesting as? NativeFullScreenThinkingBody)
        #expect(timelineFirstView(ofType: AssistantMarkdownContentView.self, in: body) == nil)
        #expect(body.debugTextViewForTesting.text == "**Considering** the first option")
        #expect(body.debugFollowsTailForTesting)
    }


    @Test("virtualized thinking reports document line ranges and preserves selection")
    func virtualizedThinkingUsesDocumentLineRanges() async throws {
        let lineCount = 12_000
        let target = "Thinking line \(lineCount) with selectable context."
        let initial = (1...lineCount).map {
            "Thinking line \($0) with selectable context."
        }.joined(separator: "\n")
        var captured: ReviewCommentSelectionRequest?
        let body = NativeFullScreenThinkingBody(
            content: initial,
            palette: ThemeID.dark.palette,
            readerPreferences: FullScreenReaderContentFamily.markdown.defaultPreferences,
            reviewCommentSelectionRouter: ReviewCommentSelectionRouter { captured = $0 },
            reviewCommentSourceContext: ReviewCommentSourceContext(
                sessionId: "session-1",
                surface: .fullScreenThinking,
                sourceLabel: "Thinking"
            )
        )
        let fixture = attach(body)
        _ = fixture
        body.layoutIfNeeded()
        let textView = try #require(timelineAllTextViews(in: body).first {
            timelineRenderedText(of: $0).contains(target)
        })
        let selectedRange = (timelineRenderedText(of: textView) as NSString).range(of: target)
        textView.selectedRange = selectedRange

        let menu = try #require(body.textView(
            textView,
            editMenuForTextIn: selectedRange,
            suggestedActions: [UIAction(title: "Copy") { _ in }]
        ))
        let commentAction = try #require(menu.children.first as? UIAction)
        let button = UIButton(type: .system)
        button.addAction(commentAction, for: .touchUpInside)
        button.sendActions(for: .touchUpInside)

        #expect(captured?.selectedText == target)
        #expect(captured?.source.lineRange == lineCount...lineCount)
        #expect(!body.debugFollowsTailForTesting)

        body.apply(ThinkingSnapshot(text: initial + "\nA detached append.", isDone: false), rebuild: { _ in })
        await drainMutableMarkdownQueue()
        body.layoutIfNeeded()
        let updatedTextView = try #require(timelineAllTextViews(in: body).first {
            timelineRenderedText(of: $0).contains(target)
        })

        #expect(!body.debugFollowsTailForTesting)
        #expect(updatedTextView.selectedRange == selectedRange)
    }

    @Test("large thinking completion keeps the immutable Markdown handoff")
    func largeThinkingCompletionUsesImmutableMarkdown() async throws {
        let initial = String(repeating: "word ", count: 30_000)
        let stream = ReaderTrace(ThinkingSnapshot(text: initial, isDone: false))
        let controller = makeController(
            content: .thinking(content: stream.snapshot.text, trace: stream)
        )
        let liveBody = try #require(controller.installedBodyViewForTesting as? NativeFullScreenThinkingBody)
        #expect(liveBody.debugVirtualizationDiagnosticsForTesting != nil)

        stream.update(ThinkingSnapshot(text: initial + "\nFinal **thought**.", isDone: true))
        await drainMutableMarkdownQueue()
        controller.view.layoutIfNeeded()

        #expect(controller.installedBodyViewForTesting !== liveBody)
        let completedBody = try #require(
            controller.installedBodyViewForTesting as? NativeFullScreenMarkdownBody
        )
        await completedBody.debugWaitForDocumentPreparationForTesting()
        controller.view.layoutIfNeeded()
        let collection = try #require(
            timelineFirstView(ofType: UICollectionView.self, in: completedBody)
        )
        #expect(maximumOffsetY(collection) - collection.contentOffset.y < 1)
    }



    @Test("thinking completion swaps the live plain text body for immutable Markdown")
    func thinkingCompletionSwapsToImmutableMarkdown() async throws {
        let stream = ReaderTrace(ThinkingSnapshot(text: "Considering", isDone: false))
        let controller = makeController(
            content: .thinking(content: stream.snapshot.text, trace: stream)
        )
        let liveBody = try #require(controller.installedBodyViewForTesting as? NativeFullScreenThinkingBody)

        stream.update(ThinkingSnapshot(text: "Considering\n\nFinal **answer**.", isDone: true))
        await drainMutableMarkdownQueue()
        controller.view.layoutIfNeeded()

        #expect(controller.installedBodyViewForTesting !== liveBody)
        let completedBody = try #require(
            controller.installedBodyViewForTesting as? NativeFullScreenMarkdownBody
        )
        #expect(timelineFirstView(ofType: NativeFullScreenThinkingBody.self, in: completedBody) == nil)
        let rendered = timelineAllTextViews(in: completedBody).map(timelineRenderedText).joined(separator: "\n")
        #expect(rendered.contains("Final answer."))
        #expect(!rendered.contains("**answer**"))
    }

    @Test("thinking completion waits for viewport interaction and restores detached intent")
    func thinkingCompletionDefersDuringInteraction() async throws {
        let initial = tallMarkdown(paragraphs: 55)
        let stream = ReaderTrace(ThinkingSnapshot(text: initial, isDone: false))
        let controller = makeController(
            content: .thinking(content: stream.snapshot.text, trace: stream)
        )
        let liveBody = try #require(
            controller.installedBodyViewForTesting as? NativeFullScreenThinkingBody
        )
        let textView = liveBody.debugTextViewForTesting
        liveBody.scrollViewWillBeginDragging(textView)
        let detachedY = max(80, maximumOffsetY(textView) / 2)
        textView.contentOffset.y = detachedY

        let final = initial + "\n\n" + tallMarkdown(paragraphs: 20)
        stream.update(ThinkingSnapshot(text: final, isDone: true))
        controller.view.layoutIfNeeded()

        #expect(controller.installedBodyViewForTesting === liveBody)
        #expect(abs(textView.contentOffset.y - detachedY) < 1)

        liveBody.scrollViewDidEndDragging(textView, willDecelerate: true)
        #expect(controller.installedBodyViewForTesting === liveBody)
        liveBody.scrollViewDidEndDecelerating(textView)
        await drainMutableMarkdownQueue()
        controller.view.layoutIfNeeded()
        await drainMutableMarkdownQueue()

        let completedBody = try #require(
            controller.installedBodyViewForTesting as? NativeFullScreenMarkdownBody
        )
        let collection = try #require(
            timelineFirstView(ofType: UICollectionView.self, in: completedBody)
        )
        collection.layoutIfNeeded()
        #expect(collection.contentOffset.y > 28)
        #expect(maximumOffsetY(collection) - collection.contentOffset.y > 28)
    }

    @Test("markdown viewport restore is keyed by file path")
    func markdownViewportRestoreIsKeyedByFilePath() {
        #expect(FullScreenMarkdownViewportRestoreState.key(filePath: "docs/README.md") == "docs/README.md")

        var store = FullScreenMarkdownViewportRestoreState()
        let detached = FullScreenMarkdownViewportIntent.detached(
            FullScreenMarkdownViewportAnchor(
                segmentID: nil,
                offsetInItem: 12,
                absoluteOffset: 240
            )
        )
        store["docs/README.md"] = detached

        #expect(store["docs/README.md"] == detached)
        #expect(store["docs/other.md"] == nil)

        store["docs/README.md"] = .top
        store["docs/other.md"] = detached

        #expect(store["docs/README.md"] == .top)
        #expect(store["docs/other.md"] == detached)
    }

    @Test("unlaid-out remake top does not clobber a stored mid-document intent")
    func unlaidOutRemakeTopDoesNotClobberStoredMidDocumentIntent() {
        let filePath = ".pi/markdown-rendering-stress-test.md"
        var store = FullScreenMarkdownViewportRestoreState()
        let detached = FullScreenMarkdownViewportIntent.detached(
            FullScreenMarkdownViewportAnchor(
                segmentID: nil,
                offsetInItem: 18,
                absoluteOffset: 640
            )
        )
        store[filePath] = detached

        let remake = FullScreenCodeViewController(
            content: .markdown(content: "# Stress\n\nParagraph", filePath: filePath),
            presentationMode: .embedded(onDismiss: {}),
            markdownViewportIntent: store[filePath],
            onMarkdownViewportIntentChange: { store[filePath] = $0 }
        )
        remake.loadViewIfNeeded()
        #expect(remake.installedBodyViewForTesting is NativeFullScreenMarkdownBody)
        remake.viewWillDisappear(false)

        #expect(store[filePath] == detached)
        #expect(store[filePath] != .top)
    }





    /// Waits until the reader has rendered, has no layout pass queued, and any
    /// restore it was given has landed.
    private func settle(_ body: NativeFullScreenMarkdownBody, in controller: UIViewController) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10)) {
            controller.view.layoutIfNeeded()
            return body.debugRenderedSegmentCountForTesting > 0
                && !body.debugHasDeferredReaderWorkForTesting
                && body.viewportIntent != nil
        }
    }



    @Test("tail following and detached reading remain viewport-owner decisions")
    func viewportTailAndDetachedIntent() async throws {
        let initial = tallMarkdown(paragraphs: 65)
        let body = makeBody(content: initial)
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }
        let scroll = body.debugMutableScrollViewForTesting

        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()
        let firstBottom = maximumOffsetY(scroll)
        #expect(abs(scroll.contentOffset.y - firstBottom) < 1)

        body.update(content: initial + "\n\nA new live tail paragraph.", isStreaming: true)
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()
        #expect(abs(scroll.contentOffset.y - maximumOffsetY(scroll)) < 1)

        body.scrollViewWillBeginDragging(scroll)
        let detachedY = max(80, maximumOffsetY(scroll) / 2)
        scroll.contentOffset.y = detachedY
        body.scrollViewDidEndDragging(scroll, willDecelerate: false)
        body.update(content: initial + "\n\nA new live tail paragraph grows again.", isStreaming: true)
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()

        #expect(abs(scroll.contentOffset.y - detachedY) < 1)
        #expect(maximumOffsetY(scroll) - scroll.contentOffset.y > 28)
    }

    @Test("live bursts apply immediately while completion still swaps once")
    func liveBurstCadenceAndCompletionFlush() throws {
        let body = makeBody(content: "Initial")
        let initialApplyCount = body.debugMutableApplyCountForTesting

        for index in 0..<12 {
            body.update(content: "Initial \(index)", isStreaming: true)
        }

        #expect(body.debugMutableApplyCountForTesting == initialApplyCount + 12)

        body.update(content: "Final bytes", isStreaming: false)
        #expect(body.debugIsShowingImmutableReaderForTesting)
    }

    @Test("completion flushes once and defers immutable swap during UIKit interaction")
    func completionDefersSwapAndTransitionsOnce() async throws {
        let initial = tallMarkdown(paragraphs: 40)
        let body = makeBody(content: initial)
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }

        body.debugSetViewportInteractingForTesting(true)
        let final = initial + "\n\n## Final section"
        body.update(content: final, isStreaming: false)
        fixture.window.layoutIfNeeded()

        #expect(!body.debugIsShowingImmutableReaderForTesting)
        let mutableText = timelineAllTextViews(in: body).map(timelineRenderedText).joined(separator: "\n")
        #expect(mutableText.contains("Final section"))

        body.debugSetViewportInteractingForTesting(false)
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()

        #expect(body.debugIsShowingImmutableReaderForTesting)
        #expect(body.debugTransitionCountForTesting == 1)
        #expect(timelineFirstView(ofType: NativeFullScreenMarkdownBody.self, in: body) != nil)

        body.update(content: final, isStreaming: false)
        #expect(body.debugTransitionCountForTesting == 1)
    }

    @Test("live-source completion keeps the wrapper and installs the immutable reader once")
    func liveSourceCompletionUsesOneWayTransition() async throws {
        let initial = tallMarkdown(paragraphs: 35)
        let context = MarkdownResourceAccess(
            identity: .init(
                serverID: "server-1",
                workspaceID: "workspace-1",
                sessionID: "session-1",
                serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
            ),
            fetchWorkspaceFile: served { _, _ in Data() }
        )
        let stream = ReaderTrace(SourceSnapshot(
            text: initial,
            filePath: "docs/Draft.md",
            isDone: false,
            finalContent: .markdown(content: initial, filePath: "docs/Draft.md", resourceAccess: context)
        ), isNews: SourceSnapshot.isNews)
        let controller = makeController(content: .liveSource(stream))
        let wrapper = try #require(
            controller.installedBodyViewForTesting as? NativeMutableFullScreenMarkdownBody
        )

        let final = initial + "\n\nDone."
        stream.update(SourceSnapshot(
            text: final,
            filePath: "docs/Draft.md",
            isDone: true,
            finalContent: .markdown(content: final, filePath: "docs/Draft.md", resourceAccess: context)
        ))
        await drainMutableMarkdownQueue()
        controller.view.layoutIfNeeded()

        #expect(controller.installedBodyViewForTesting === wrapper)
        #expect(wrapper.debugIsShowingImmutableReaderForTesting)
        #expect(wrapper.debugTransitionCountForTesting == 1)
    }


    @Test("detached mid-document position survives a large final append")
    func completionPreservesDetachedContentAnchor() async throws {
        let initial = tallMarkdown(paragraphs: 45)
        let body = makeBody(content: initial)
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()

        let scroll = body.debugMutableScrollViewForTesting
        body.scrollViewWillBeginDragging(scroll)
        let detachedY = max(80, maximumOffsetY(scroll) / 2)
        scroll.contentOffset.y = detachedY
        body.scrollViewDidEndDragging(scroll, willDecelerate: false)
        fixture.window.layoutIfNeeded()

        let visibleBefore = try #require(firstVisibleParagraphLabel(in: body, scrollView: scroll))
        let oldMinimumY = -scroll.adjustedContentInset.top
        let oldMaximumY = maximumOffsetY(scroll)
        let oldProgress = (detachedY - oldMinimumY) / max(oldMaximumY - oldMinimumY, 1)

        let final = initial + "\n\n" + tallMarkdown(paragraphs: 40)
        body.update(content: final, isStreaming: false)
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()
        await drainMutableMarkdownQueue()

        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        let visibleAfter = try #require(firstVisibleParagraphLabel(in: body, scrollView: collection))
        let progressRestoredY = -collection.adjustedContentInset.top
            + (maximumOffsetY(collection) + collection.adjustedContentInset.top) * oldProgress

        #expect(visibleAfter == visibleBefore)
        #expect(abs(collection.contentOffset.y - progressRestoredY) > 40)
        #expect(maximumOffsetY(collection) - collection.contentOffset.y > 28)
    }

    @Test("attached short viewport captures tail instead of top")
    func capturingPrefersFollowsTailOverTop() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        scroll.contentSize = CGSize(width: 393, height: 220)
        scroll.contentOffset = .zero

        let intent = FullScreenMarkdownViewportIntent.capturing(
            scrollView: scroll,
            followsTail: true
        )

        #expect(intent == .tail)
        #expect(scroll.contentSize.height < scroll.bounds.height)
    }

    @Test("detached short viewport that still fits is not classified as tail")
    func capturingPrefersTopWhenDetachedShortViewportFits() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        scroll.contentSize = CGSize(width: 393, height: 220)
        scroll.contentOffset = .zero

        let intent = FullScreenMarkdownViewportIntent.capturing(
            scrollView: scroll,
            followsTail: false
        )

        #expect(intent == .top)
        #expect(scroll.contentSize.height < scroll.bounds.height)
    }






    @Test("tail intent survives a large final completion burst")
    func completionPreservesTailIntent() async throws {
        let initial = tallMarkdown(paragraphs: 45)
        let body = makeBody(content: initial)
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()
        #expect(abs(body.debugMutableScrollViewForTesting.contentOffset.y - maximumOffsetY(body.debugMutableScrollViewForTesting)) < 1)

        let final = initial + "\n\n" + tallMarkdown(paragraphs: 20)
        body.update(content: final, isStreaming: false)
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()
        await drainMutableMarkdownQueue()

        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        #expect(abs(collection.contentOffset.y - maximumOffsetY(collection)) < 1)
        #expect(timelineAllTextViews(in: body.debugMarkdownViewForTesting).isEmpty)
    }

    @Test("completion uses final file and workspace context")
    func completionUsesFinalSourceContext() async throws {
        let initialContext = MarkdownResourceAccess(
            identity: .init(
                workspaceID: "workspace-a",
                serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
            ),
            fetchWorkspaceFile: served { _, _ in Data() }
        )
        let initial = "# Draft\n\nProvisional"
        let stream = ReaderTrace(SourceSnapshot(
            text: initial,
            filePath: "old/Draft.md",
            isDone: false,
            finalContent: .markdown(content: initial, filePath: "old/Draft.md", resourceAccess: initialContext)
        ), isNews: SourceSnapshot.isNews)
        let controller = makeController(content: .liveSource(stream))
        let wrapper = try #require(controller.installedBodyViewForTesting as? NativeMutableFullScreenMarkdownBody)
        let finalContext = MarkdownResourceAccess(
            identity: .init(
                workspaceID: "workspace-b",
                serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
            ),
            fetchWorkspaceFile: served { _, _ in Data() }
        )
        let final = initial + "\n\n![final](images/final.png)"
        stream.update(SourceSnapshot(
            text: final,
            filePath: "new/Final.md",
            isDone: true,
            finalContent: .markdown(content: final, filePath: "new/Final.md", resourceAccess: finalContext)
        ))
        await drainMutableMarkdownQueue()
        controller.view.layoutIfNeeded()

        let reader = try #require(timelineFirstView(ofType: NativeFullScreenMarkdownBody.self, in: wrapper))
        let imageURL = try #require(reader.debugRenderedSegmentsForTesting.compactMap { segment -> URL? in
            guard case .image(_, let url, _) = segment else { return nil }
            return url
        }.first)
        #expect(imageURL.path.contains("/workspaces/workspace-b/"))
        #expect(imageURL.path.hasSuffix("/new/images/final.png"))
    }



    @Test("mutable context preserves image fetch, reader preferences, and review comments")
    func contextFlowsThroughSharedRenderer() async throws {
        let sourceContext = ReviewCommentSourceContext(
            sessionId: "session-1",
            surface: .fullScreenMarkdown,
            sourceLabel: "Draft",
            filePath: "docs/Draft.md",
            languageHint: "markdown"
        )
        var fetched: (String, String)?
        let body = NativeMutableFullScreenMarkdownBody(
            content: "# Draft\n\nReview this paragraph.\n\n![local](images/local.png)",
            isStreaming: true,
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: ReviewCommentSelectionRouter { _ in },
            reviewCommentSourceContext: sourceContext,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "workspace-1",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { workspaceID, path in
                    fetched = (workspaceID, path)
                    return try #require(Self.pngData())
                }
            ),
            sourceFilePath: "docs/Draft.md",
            readerPreferences: .init(textScale: 1.25, spacing: .relaxed)
        )
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }

        let fetchedLocal = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            fetched != nil
        }
        #expect(fetchedLocal)
        #expect(fetched?.0 == "workspace-1")
        #expect(fetched?.1 == "docs/images/local.png")

        let textView = try #require(timelineAllTextViews(in: body).first {
            timelineRenderedText(of: $0).contains("Review this paragraph")
        })
        #expect((textView.font?.pointSize ?? 0) > AppFont.messageBody.pointSize)
        let menu = try #require(textView.delegate?.textView?(
            textView,
            editMenuForTextIn: NSRange(location: 0, length: 6),
            suggestedActions: [UIAction(title: "Copy") { _ in }]
        ))
        #expect((menu.children.first as? UIAction)?.title == "Comment")
    }

    @Test("mutable context preserves markdown video source through live render and immutable handoff")
    func videoSourceFlowsThroughSharedRenderer() async throws {
        var resolved = 0
        let provider: MarkdownVideoMediaSourceProvider = { _ in
            resolved += 1
            throw CocoaError(.fileNoSuchFile)
        }
        let body = NativeMutableFullScreenMarkdownBody(
            content: "Before\n\n![[movie.mp4]]\n\nAfter",
            isStreaming: true,
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    serverID: "server-1",
                    workspaceID: "workspace-1",
                    sessionID: "session-1",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                makeMarkdownVideoSource: provider
            ),
            sourceFilePath: "docs/Draft.md"
        )
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }

        let liveVideoMounted = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            timelineFirstView(ofType: NativeMarkdownVideoView.self, in: body) != nil
        }
        #expect(liveVideoMounted)
        let liveResolved = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            resolved > 0
        }
        #expect(liveResolved)
        #expect(resolved >= 1)

        let resolvedBeforeHandoff = resolved
        body.update(
            content: "Before\n\n![[movie.mp4]]\n\nAfter\n\nDone.",
            isStreaming: false,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    serverID: "server-1",
                    workspaceID: "workspace-1",
                    sessionID: "session-1",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                makeMarkdownVideoSource: provider
            ),
            sourceFilePath: "docs/Draft.md"
        )
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()

        #expect(body.debugIsShowingImmutableReaderForTesting)
        let immutableVideoMounted = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            timelineFirstView(ofType: NativeMarkdownVideoView.self, in: body) != nil
        }
        #expect(immutableVideoMounted)
        let handoffResolved = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            resolved > resolvedBeforeHandoff
        }
        #expect(handoffResolved)
    }

    @Test("stream completion hands the final providers to the immutable reader")
    func completionUsesFinalProviders() async throws {
        var initialResolved = 0
        var finalResolved = 0
        let identity = MarkdownResourceAccess.Identity(
            serverID: "server-1",
            workspaceID: "workspace-1",
            sessionID: "session-1",
            serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
        )
        let initialAccess = MarkdownResourceAccess(
            identity: identity,
            makeMarkdownVideoSource: { _ in
                initialResolved += 1
                throw CocoaError(.fileNoSuchFile)
            }
        )
        // Same identity, fresh providers: a stream completion must not keep the old ones.
        let finalAccess = MarkdownResourceAccess(
            identity: identity,
            makeMarkdownVideoSource: { _ in
                finalResolved += 1
                throw CocoaError(.fileNoSuchFile)
            }
        )
        let body = NativeMutableFullScreenMarkdownBody(
            content: "Before\n\n![[movie.mp4]]\n\nAfter",
            isStreaming: true,
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: initialAccess,
            sourceFilePath: "docs/Draft.md"
        )
        let fixture = attach(body)
        defer { fixture.window.isHidden = true }
        let liveResolved = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            initialResolved > 0
        }
        #expect(liveResolved)
        let initialBeforeHandoff = initialResolved

        body.update(
            content: "Before\n\n![[movie.mp4]]\n\nAfter\n\nDone.",
            isStreaming: false,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: finalAccess,
            sourceFilePath: "docs/Draft.md"
        )
        await drainMutableMarkdownQueue()
        fixture.window.layoutIfNeeded()

        #expect(body.debugIsShowingImmutableReaderForTesting)
        let handoffResolved = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            finalResolved > 0
        }
        #expect(handoffResolved)
        #expect(initialResolved == initialBeforeHandoff)
    }


    private func makeController(content: FullScreenCodeContent) -> FullScreenCodeViewController {
        let controller = FullScreenCodeViewController.makeHarnessController(
            content: content,
            reviewCommentSelectionContext: ReviewCommentSelectionContext(
                dispatcher: ReviewCommentSelectionRouter { _ in },
                sessionId: "session-1",
                sourceLabel: "Full Screen"
            )
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 844)
        controller.view.layoutIfNeeded()
        return controller
    }

    private func attachMarkdownController(
        content: String,
        filePath: String,
        intent: FullScreenMarkdownViewportIntent? = nil,
        onIntentChange: ((FullScreenMarkdownViewportIntent) -> Void)? = nil
    ) -> (controller: FullScreenCodeViewController, window: UIWindow) {
        let controller = FullScreenCodeViewController(
            content: .markdown(content: content, filePath: filePath),
            presentationMode: .embedded(onDismiss: {}),
            markdownViewportIntent: intent,
            onMarkdownViewportIntentChange: onIntentChange
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        return (controller, window)
    }

    private func makeBody(content: String) -> NativeMutableFullScreenMarkdownBody {
        NativeMutableFullScreenMarkdownBody(
            content: content,
            isStreaming: true,
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
    }

    private func attach(_ body: UIView) -> (window: UIWindow, host: UIViewController) {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        body.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            body.topAnchor.constraint(equalTo: host.view.topAnchor),
            body.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
        ])
        host.view.layoutIfNeeded()
        return (window, host)
    }

    private func tallMarkdown(paragraphs: Int) -> String {
        (0..<paragraphs).map { index in
            "Paragraph \(index) with enough streaming Markdown text to wrap across several lines in the full-screen viewport."
        }.joined(separator: "\n\n")
    }

    private func maximumOffsetY(_ scrollView: UIScrollView) -> CGFloat {
        max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
    }

    private func firstVisibleParagraphLabel(in root: UIView, scrollView: UIScrollView) -> String? {
        let visibleTop = scrollView.contentOffset.y + 8
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
        for textView in timelineAllTextViews(in: root) {
            let frame = textView.convert(textView.bounds, to: scrollView)
            guard frame.maxY > visibleTop, frame.minY < visibleBottom else { continue }
            let point = CGPoint(x: 8, y: max(0, visibleTop - frame.minY))
            // The top can fall on the blank line between two paragraphs, whose
            // enclosing paragraph is empty: the first one read is then the
            // next, so read from the paragraph's start onward.
            guard let position = textView.closestPosition(to: point),
                  let start = textView.tokenizer.rangeEnclosingPosition(
                    position,
                    with: .paragraph,
                    inDirection: .layout(.right)
                  )?.start ?? Optional(position),
                  let rest = textView.textRange(from: start, to: textView.endOfDocument),
                  let text = textView.text(in: rest),
                  let match = text.range(of: #"Paragraph \d+"#, options: .regularExpression)
            else { continue }
            return String(text[match])
        }
        return nil
    }

    private func drainMutableMarkdownQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private static func pngData() -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        return renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.pngData()
    }
}
