import SwiftUI
import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Native full-screen terminal sidecar windows")
struct NativeFullScreenTerminalWindowTests {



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

    /// The command is drawn once, however often its output grows, also when a
    /// long output moves into chunks.
    @Test(arguments: [1, 120]) func outputGrowthKeepsTheCommandHighlight(commandLines: Int) async throws {
        let command = (0..<commandLines).map { "echo 'step \($0)' && ls -la" }.joined(separator: "\n")
        let body = NativeFullScreenTerminalBody(content: "start\n", command: command, isStreaming: false,
            palette: ThemeRuntimeState.currentThemeID().palette,
            reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        body.frame = host.bounds
        host.addSubview(body)
        host.layoutIfNeeded()
        // Opened on a finished frame, so it stays at the command, not the tail.
        var output = "start\n"
        for index in 0..<5 {
            output += "line \(index)\n"
            body.apply(TerminalSnapshot(output: output, command: command, isDone: false))
        }
        output += String(repeating: "a long line of output\n", count: 1_200)
        body.apply(TerminalSnapshot(output: output, command: command, isDone: true))
        let coloured = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.layoutIfNeeded()
            let shown = Self.textViews(in: body).filter { $0.textStorage.string == command }
            return body.virtualizationDiagnosticsForTesting() != nil && shown.count == 2 && shown.allSatisfy { view in
                var colors: Set<UIColor> = []
                let text = view.textStorage
                text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                    if let color = value as? UIColor { colors.insert(color) }
                }
                return colors.count >= 2
            }
        }
        #expect(coloured)
        #expect(body.debugCommandHighlightWorkCountForTesting == 1)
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
        interaction.dismissFindNavigator()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !interaction.isFindNavigatorVisible && !body.isFirstResponder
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
