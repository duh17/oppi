import SwiftUI
import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Native full-screen terminal sidecar windows")
struct NativeFullScreenTerminalWindowTests {
    @Test func terminalBodyPaintsFirstWindowAndLaterCursorRewrite() async throws {
        let previousTheme = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(previousTheme) }
        ThemeRuntimeState.setThemeID(.dark)
        let first = "\u{1B}[32m" + String(repeating: "green line\n", count: 20_000)
        let rest = "\u{1B}[1A\r\u{1B}[2Kstill green after cursor rewrite\n"
        let body = NativeFullScreenTerminalBody(content: first, command: "bash",
            palette: ThemeID.dark.palette, reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        body.frame = host.bounds
        host.addSubview(body)
        host.layoutIfNeeded()

        let firstPaint = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            guard let diagnostics = body.virtualizationDiagnosticsForTesting() else { return false }
            return diagnostics.retainedSourceUTF8Count == first.utf8.count
                && diagnostics.chunkCount > 1 && diagnostics.mountedUTF16Count > 0
        }
        #expect(firstPaint)
        let before = try #require(body.virtualizationDiagnosticsForTesting())
        #expect(before.retainedSourceUTF8Count < (first + rest).utf8.count)
        #expect(before.mountedUTF16Count < first.utf16.count / 4)

        body.appendOutputWindow(rest)
        let appended = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            guard let diagnostics = body.virtualizationDiagnosticsForTesting() else { return false }
            return diagnostics.retainedSourceUTF8Count == (first + rest).utf8.count
                && diagnostics.chunkCount > 1 && diagnostics.mountedUTF16Count > 0
        }
        #expect(appended)
        let collection = try #require(body.subviews.compactMap { $0 as? UICollectionView }.first)
        collection.setContentOffset(CGPoint(x: 0, y: max(0, collection.contentSize.height - collection.bounds.height)), animated: false)
        let rewritten = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("still green after cursor rewrite") }
        }
        #expect(rewritten)
        let view = try #require(Self.visibleTextViews(in: collection).first { $0.textStorage.string.contains("still green after cursor rewrite") })
        let range = (view.textStorage.string as NSString).range(of: "still green")
        #expect(view.textStorage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
            == ThemeID.dark.palette.green)
        #expect(body.virtualizationDiagnosticsForTesting()?.cachedChunkCount ?? 100 <= 14)
    }

    @Test func liveReplayKeepsMountedReaderAndDetachedViewport() async throws {
        let first = (0..<20_000).map { "line \($0)\n" }.joined()
        let body = NativeFullScreenTerminalBody(content: first, command: nil, isStreaming: true,
            palette: ThemeRuntimeState.currentThemeID().palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        body.frame = host.bounds
        host.addSubview(body)
        let ready = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return (body.virtualizationDiagnosticsForTesting()?.mountedUTF16Count ?? 0) > 0
        }
        #expect(ready)
        let collection = try #require(body.subviews.compactMap { $0 as? UICollectionView }.first)
        body.scrollViewWillBeginDragging(collection)
        collection.setContentOffset(CGPoint(x: 0, y: collection.contentSize.height / 2), animated: false)
        host.layoutIfNeeded()
        #expect(Self.visibleTextViews(in: collection).contains { !$0.textStorage.string.isEmpty },
            "A newly mounted bounded chunk must be readable before yielding to cache warmup")
        let midpointPainted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return (body.virtualizationDiagnosticsForTesting()?.mountedUTF16Count ?? 0) > 0
                && Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("line ") }
        }
        #expect(midpointPainted)
        let before = try #require(body.virtualizationDiagnosticsForTesting())
        let offset = collection.contentOffset.y
        body.apply(TerminalSnapshot(output: first + "pending", command: nil, isDone: false))
        let latest = first + "pending\r\u{1B}[2Kcomplete\n" + String(repeating: "after\n", count: 20_000)
        body.apply(TerminalSnapshot(output: latest, command: nil, isDone: false))
        // These synchronous observations catch unmounting/cancel-on-every-delta,
        // before either worker can commit a replacement index.
        #expect(body.virtualizationDiagnosticsForTesting()?.chunkCount == before.chunkCount)
        #expect(body.virtualizationDiagnosticsForTesting()?.mountedUTF16Count ?? 0 > 0)
        var blankBeforeLatest = false
        let rebuilt = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            guard let diagnostics = body.virtualizationDiagnosticsForTesting() else { return false }
            let readable = Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("line ") }
            if diagnostics.chunkCount <= before.chunkCount, !readable { blankBeforeLatest = true }
            return diagnostics.chunkCount > before.chunkCount && readable
        }
        #expect(rebuilt)
        #expect(!blankBeforeLatest, "The mounted reader must remain readable between coalesced commits")
        #expect(abs(collection.contentOffset.y - offset) < 1)
        collection.setContentOffset(CGPoint(x: 0, y: max(0, collection.contentSize.height - collection.bounds.height)), animated: false)
        let tailPainted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("after") }
        }
        #expect(tailPainted)
        #expect(body.virtualizationDiagnosticsForTesting()?.cachedChunkCount ?? 100 <= 14)
        #expect(await body.resolvedCopyText() == first + "complete\n" + String(repeating: "after\n", count: 20_000))
    }

    @Test func coldReaderPaintsIntermediateIndexWhileLargerReplayRuns() async throws {
        let first = String(repeating: "cold line\n", count: 20_000)
        let latest = first + String(repeating: "later line\n", count: 100_000) + "final marker\n"
        let body = NativeFullScreenTerminalBody(content: first, command: nil, isStreaming: true,
            palette: ThemeRuntimeState.currentThemeID().palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        body.frame = host.bounds
        host.addSubview(body)
        host.layoutIfNeeded()
        // Queue the larger successor before the actor yields to the first worker.
        body.apply(TerminalSnapshot(output: latest, command: nil, isDone: false))
        let collection = try #require(body.subviews.compactMap { $0 as? UICollectionView }.first)
        let intermediatePainted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            guard let diagnostics = body.virtualizationDiagnosticsForTesting() else { return false }
            // Coarse disjoint sizes distinguish the two indexes, not exact
            // chunking. No command cell can masquerade as output paint.
            return diagnostics.retainedSourceUTF8Count == latest.utf8.count
                && diagnostics.chunkCount > 0 && diagnostics.chunkCount < 500
                && Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("cold line") }
        }
        #expect(intermediatePainted, "A queued successor must not starve initial output paint")
        let latestPainted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return Self.visibleTextViews(in: collection).contains { $0.textStorage.string.contains("final marker") }
        }
        #expect(latestPainted)
        #expect(body.virtualizationDiagnosticsForTesting()?.cachedChunkCount ?? 100 <= 14)
    }

    @Test func copyInterpretsCompleteSidecarAsOneTerminal() async throws {
        let first = "head\n\u{1B}[32mpending\n"
        let rest = "\u{1B}[1A\r\u{1B}[2Kcomplete\u{1B}[0m\n"
        let total = (first + rest).utf8.count
        let source = ToolOutputSidecarWindowSource(
            loadFirst: { .init(text: first, endByteOffset: first.utf8.count, totalBytes: total) },
            loadNext: { offset in
                offset == first.utf8.count ? .init(text: rest, endByteOffset: total, totalBytes: total) : nil
            })
        let body = NativeFullScreenTerminalBody(content: first, command: "bash",
            palette: ThemeRuntimeState.currentThemeID().palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil, sidecarSource: source)
        #expect(await body.resolvedCopyText() == "head\ncomplete\n")
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        body.frame = host.bounds
        host.addSubview(body)
        let painted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            return Self.textViews(in: body).contains { $0.textStorage.string.contains("head\ncomplete") }
        }
        #expect(painted)
        #expect(!Self.textViews(in: body).contains { $0.textStorage.string.contains("pending") })
    }

    @Test func fullScreenCopyButtonUsesResolvedOutput() async throws {
        let raw = "working 10%\r\u{1B}[2K\u{1B}[32mworking 100%\u{1B}[0m\n"
        let controller = FullScreenCodeViewController(
            content: .terminal(content: raw, command: "bash", trace: nil, sidecarSource: nil))
        controller.loadViewIfNeeded()
        var copied: String?
        FullScreenCopyDestination.testWriteOverride = { copied = $0 }
        defer { FullScreenCopyDestination.testWriteOverride = nil }
        _ = controller.perform(Selector("copyTapped"))
        let wrote = await waitForMainActorCondition(timeout: .seconds(3)) { copied != nil }
        #expect(wrote)
        #expect(copied == "working 100%\n")
    }

    /// With the find bar showing, new output drops the marks without searching
    /// or scrolling; the next Next searches the new output, and a search after
    /// the output grows into chunks finds every match in them.
    @Test func findAfterTheOutputChangesSearchesTheNewOutput() async throws {
        let body = NativeFullScreenTerminalBody(content: "alpha needle\n", command: nil, isStreaming: true,
            palette: ThemeRuntimeState.currentThemeID().palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = UIViewController()
        window.rootViewController = root
        let previousKey = scene.keyWindow
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        body.frame = root.view.bounds
        root.view.addSubview(body)
        root.view.layoutIfNeeded()
        let interaction = try #require(body.activeFindInteraction)
        #expect(body.becomeFirstResponder())
        // Showing the bar is two transitions: the bar rides in on the body, then its
        // search field takes the focus and the keyboard moves again. Only the second's
        // end leaves nothing in flight.
        #expect(await Self.keyboardTransition(UIResponder.keyboardDidShowNotification, endsWhen: {
            interaction.isFindNavigatorVisible && !body.isFirstResponder
        }) {
            interaction.presentFindNavigator(showingReplace: false)
        }, "the find bar finishes showing with its search field focused")
        let session = try #require(interaction.activeFindSession as? SegmentedFindSession)

        // The search starts once its text is built off the main thread.
        session.performSearch(query: "needle", options: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { session.resultCount == 1 })
        #expect(Self.marksNeedle(in: body))

        body.apply(TerminalSnapshot(output: "alpha needle\nbeta needle\n", command: nil, isDone: false))
        #expect(!Self.marksNeedle(in: body), "new output drops the old marks")
        #expect(session.search == nil, "new output starts no search, so nothing scrolls")

        session.highlightNextResult(in: .forward)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { session.resultCount == 2 },
                "Next searches the new output")

        let long = (0..<4_000).map { "line \($0) needle\n" }.joined()
        body.apply(TerminalSnapshot(output: long, command: nil, isDone: false))
        let chunked = await waitForMainActorCondition(timeout: .seconds(5)) {
            (body.virtualizationDiagnosticsForTesting()?.chunkCount ?? 0) > 1
        }
        #expect(chunked)
        session.performSearch(query: "needle", options: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { session.resultCount == 4_000 },
                "a search after the switch to chunks reads them")

        // Close Find the way Done does before the window goes: ending editing
        // and hiding the key window with the bar up makes UIKit pull the bar
        // out of the keyboard window mid-transition, which crashes Auto Layout.
        #expect(await Self.keyboardTransition(UIResponder.keyboardDidHideNotification) {
            interaction.dismissFindNavigator()
        }, "the find bar finishes hiding")
    }

    /// Runs `change` and waits for the keyboard notification that ends the
    /// input-view transition it starts: the first `ended` posted while
    /// `endsWhen` holds, read as UIKit posts it. The find bar rides in the
    /// keyboard window, and changing or taking it down mid-transition crashes
    /// Auto Layout.
    private static func keyboardTransition(
        _ ended: Notification.Name,
        endsWhen settled: @escaping @MainActor @Sendable () -> Bool = { true },
        _ change: () -> Void
    ) async -> Bool {
        let flag = TransitionEnded()
        let observer = NotificationCenter.default.addObserver(forName: ended, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if settled() { flag.isSet = true }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        change()
        return await waitForMainActorCondition(timeout: .seconds(5)) { flag.isSet }
    }

    @MainActor private final class TransitionEnded {
        var isSet = false
    }

    /// Whether a shown text view marks a "needle" as a Find match.
    private static func marksNeedle(in body: UIView) -> Bool {
        textViews(in: body).contains { view in
            let range = (view.textStorage.string as NSString).range(of: "needle")
            return range.location != NSNotFound
                && view.textStorage.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil
        }
    }

    private static func visibleTextViews(in collection: UICollectionView) -> [UITextView] {
        collection.visibleCells.flatMap { textViews(in: $0) }
    }

    private static func textViews(in view: UIView) -> [UITextView] {
        (view as? UITextView).map { [$0] } ?? view.subviews.flatMap { textViews(in: $0) }
    }
}
