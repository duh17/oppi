import SwiftUI
import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Tool timeline row full-screen activation")
struct ToolTimelineRowFullScreenActivationTests {
    private struct HostHarness {
        let window: UIWindow
        let host: UIViewController
    }

    @Test("bash output activation opens full screen instead of copying")
    func bashOutputActivationOpensFullScreen() throws {
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .bash(command: "echo hi", output: "hi", unwrapped: true),
                copyCommandText: "echo hi",
                copyOutputText: "hi",
                isExpanded: true
            ),
            host: host,
            activate: { $0.performOutputActivation() }
        )
        #expect(host.presentedViewController == nil)
        guard case .terminal = opened.payload.content else {
            Issue.record("Expected terminal reader payload")
            return
        }
        harness.window.isHidden = true
    }

    @Test("bash first paint stays on the first window; copy fetches the complete sidecar")
    func bashCopyFetchesCompleteSidecarNotFirstWindow() async {
        let firstWindow = String(repeating: "a", count: 4096) + "\n"
        let full = firstWindow + "PENDING\r\u{1B}[2K\u{1B}[32mCOMPLETE-TAIL\u{1B}[0m\n"
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .bash(command: "seq", output: firstWindow, unwrapped: true),
            copyCommandText: "seq",
            copyOutputText: firstWindow,
            isExpanded: true
        )
        configuration.fetchCompleteToolOutput = { full }
        #expect(configuration.copyOutputText == firstWindow)

        let content = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            terminalTrace: nil
        )
        guard case .terminal(let rendered, _, _, _) = content else {
            Issue.record("Expected terminal full-screen content")
            return
        }
        #expect(rendered == firstWindow)

        let view = ToolTimelineRowContentView(configuration: configuration)
        let copied = await view.resolveOutputCopyText()
        #expect(copied == firstWindow + "COMPLETE-TAIL\n")
        #expect(copied?.hasSuffix("COMPLETE-TAIL\n") == true)
        #expect(copied?.contains("PENDING") == false)
        #expect(copied?.contains("\u{1B}") == false)
    }

    @Test("no reader opens on a preview while the row fetches its whole output")
    func readerWaitsForTheWholeOutput() throws {
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .bash(command: "cat big.log", output: "first 4 KB", unwrapped: true),
            copyCommandText: "cat big.log",
            copyOutputText: "first 4 KB",
            isExpanded: true
        )
        configuration.awaitsCompleteOutput = true
        configuration.previewOutputNote = "Output preview only · Loading full output…"
        #expect(ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration, outputCopyText: "first 4 KB", interactionPolicy: nil,
            terminalTrace: nil, sourceTrace: nil
        ) == nil)
        #expect(!ToolTimelineRowFullScreenSupport.terminalTraceUpdate(configuration: configuration).isDone)

        var sourceConfig = makeTimelineToolConfiguration(
            expandedContent: .code(text: "let x = 1", language: .swift, startLine: 1, filePath: "App.swift"),
            copyOutputText: "let x = 1",
            toolNamePrefix: "read",
            isExpanded: true
        )
        sourceConfig.awaitsCompleteOutput = true
        sourceConfig.previewOutputNote = "Output preview only · Loading full output…"
        let awaitingSource = try #require(ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
            configuration: sourceConfig,
            outputCopyText: "let x = 1"
        ))
        #expect(!awaitingSource.isDone)

        // After a failed fetch the reader opens, but follows the row and never settles on the preview.
        configuration.awaitsCompleteOutput = false
        configuration.previewOutputNote = "Output preview only · Couldn't load full output · Tap to retry"
        let failed = ToolTimelineRowFullScreenSupport.terminalTraceUpdate(configuration: configuration)
        #expect(!failed.isDone)
        #expect(failed.previewNote == configuration.previewOutputNote)
        guard case .terminal(_, _, nil, _)? = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration, outputCopyText: "first 4 KB", interactionPolicy: nil,
            terminalTrace: nil, sourceTrace: nil
        ) else {
            Issue.record("expected a terminal reader over the failed preview")
            return
        }

        configuration.previewOutputNote = nil
        #expect(ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration, outputCopyText: "first 4 KB", interactionPolicy: nil,
            terminalTrace: nil, sourceTrace: nil
        ) != nil)
        #expect(ToolTimelineRowFullScreenSupport.terminalTraceUpdate(configuration: configuration).isDone)

        sourceConfig.awaitsCompleteOutput = false
        sourceConfig.previewOutputNote = nil
        let completedSource = try #require(ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
            configuration: sourceConfig,
            outputCopyText: "let x = 1"
        ))
        #expect(completedSource.isDone)
    }

    @Test("a row holding a preview never copies it as the whole output; a sidecar row still may")
    func previewCopyRefusesThePreview() async {
        let preview = "first 4 KB preview\n"
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .bash(command: "cat big.log", output: preview, unwrapped: true),
            copyCommandText: "cat big.log",
            copyOutputText: preview,
            isExpanded: true
        )
        configuration.previewOutputNote = "Output preview only · Couldn't load full output · Tap to retry"
        configuration.fetchCompleteToolOutput = { throw NSError(domain: "CopyTest", code: 503) }
        let view = ToolTimelineRowContentView(configuration: configuration)
        #expect(await view.resolveOutputCopyText() == nil)

        configuration.fetchCompleteToolOutput = { "   \n" }
        view.configuration = configuration
        #expect(await view.resolveOutputCopyText() == nil)

        configuration.fetchCompleteToolOutput = nil
        view.configuration = configuration
        #expect(await view.resolveOutputCopyText() == nil)

        let sentinel = "clipboard-\(UUID().uuidString)"
        UIPasteboard.general.string = sentinel
        view.copyResolvedOutput(feedbackView: view.bashToolRowView.outputContainer)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(UIPasteboard.general.string == sentinel)

        configuration.fetchCompleteToolOutput = { "WHOLE OUTPUT\n" }
        view.configuration = configuration
        #expect(await view.resolveOutputCopyText() == "WHOLE OUTPUT\n")

        // A sidecar row has no preview note: a failed fetch still copies what it holds.
        configuration.previewOutputNote = nil
        configuration.toolOutputSidecarSource = ToolOutputSidecarWindowSource(
            loadFirst: { nil },
            loadNext: { _ in nil }
        )
        configuration.fetchCompleteToolOutput = { throw NSError(domain: "CopyTest", code: 404) }
        view.configuration = configuration
        #expect(await view.resolveOutputCopyText() == preview)
    }

    @Test("activating a row that loads its whole output neither opens the preview nor copies it")
    func activationWaitsForTheWholeOutput() async {
        let preview = "first 4 KB preview\n"
        var opened: ChatReaderPayload?
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .bash(command: "cat big.log", output: preview, unwrapped: true),
            copyCommandText: "cat big.log",
            copyOutputText: preview,
            isExpanded: true
        )
        configuration.previewOutputNote = "Output preview only · Loading full output…"
        configuration.awaitsCompleteOutput = true
        configuration.fetchCompleteToolOutput = { "WHOLE OUTPUT\n" }
        configuration.openFullScreen = { opened = $0 }

        let view = ToolTimelineRowContentView(configuration: configuration)
        let sentinel = "clipboard-\(UUID().uuidString)"
        UIPasteboard.general.string = sentinel
        view.performOutputActivation()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(opened == nil)
        #expect(UIPasteboard.general.string == sentinel)
    }

    @Test("eligible current-file activation uses navigation action without presenting output")
    func currentFileActivationUsesNavigationAction() throws {
        let harness = makeHostHarness()
        let host = harness.host
        var activationCount = 0
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .markdown(text: "", filePath: "docs/current.md"),
            copyOutputText: nil,
            toolNamePrefix: "write",
            isExpanded: true
        )
        configuration.currentFileOpenIntent = .init(path: "docs/current.md")
        configuration.openCurrentFile = { _ in activationCount += 1 }
        let view = ToolTimelineRowContentView(configuration: configuration)

        host.view.addSubview(view)
        view.frame = host.view.bounds
        host.view.layoutIfNeeded()
        view.performExpandedActivation()

        #expect(activationCount == 1)
        #expect(host.presentedViewController == nil)
        let menu = view.contextMenu(for: .expanded)
        #expect(menu?.children.map(\.title) == ["Open Current File"])
        #expect(view.accessibilityCustomActions?.first?.name == "Open Current File")
        let border = try #require(view.subviews.first)
        let header = try #require(border.accessibilityElements?.first as? ToolTimelineHeaderElement)
        let headerAction = try #require(header.accessibilityCustomActions?.first)
        #expect(headerAction.name == "Open Current File")
        #expect(headerAction.target === view)
        _ = view.perform(headerAction.selector)
        #expect(activationCount == 2)

        harness.window.isHidden = true
    }

    /// A double tap on a formula in an expanded write row opened the formula's
    /// own viewer on the first tap and the file on the second: two screens
    /// pushed in a row, read as the reader flickering in. A single tap inside
    /// the row's Markdown waits until the row's double tap has failed.
    @Test("a formula's tap in an expanded Markdown row waits for the row's double tap")
    func formulaTapWaitsForTheRowDoubleTap() async throws {
        let harness = makeHostHarness()
        defer { harness.window.isHidden = true }
        let markdown = "# Math\n\nDisplay math:\n\n$$\n\\int_0^1 x\\,dx = \\frac{1}{2}\n$$\n"
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .markdown(text: markdown, filePath: "docs/math.md"),
            copyOutputText: markdown,
            toolNamePrefix: "write",
            isExpanded: true
        )
        configuration.currentFileOpenIntent = .init(path: "docs/math.md")
        configuration.openCurrentFile = { _ in }
        let view = ToolTimelineRowContentView(configuration: configuration)
        harness.host.view.addSubview(view)
        view.frame = harness.host.view.bounds

        var formula: NativeLatexBlockView?
        for _ in 0 ..< 50 where formula == nil {
            view.layoutIfNeeded()
            formula = timelineFirstView(ofType: NativeLatexBlockView.self, in: view)
            if formula == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let latex = try #require(formula, "the expanded row draws the display math")

        let formulaTaps = Self.recognizers(in: latex).compactMap { $0 as? UITapGestureRecognizer }
            .filter { $0.numberOfTapsRequired == 1 }
        #expect(!formulaTaps.isEmpty, "the formula opens on a tap")
        var rowDoubleTaps: [UITapGestureRecognizer] = []
        var ancestor = latex.superview
        while let current = ancestor, current !== harness.host.view {
            rowDoubleTaps += (current.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
                .filter { $0.numberOfTapsRequired == 2 && $0.isEnabled }
            ancestor = current.superview
        }
        #expect(!rowDoubleTaps.isEmpty, "the expanded row opens its reader on a double tap")
        for tap in formulaTaps {
            let waits = rowDoubleTaps.contains { doubleTap in
                doubleTap.delegate?.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: tap) == true
            }
            #expect(waits, "the formula's tap waits for the row's double tap to fail")
        }
    }

    private static func recognizers(in root: UIView) -> [UIGestureRecognizer] {
        (root.gestureRecognizers ?? []) + root.subviews.flatMap { recognizers(in: $0) }
    }

    @Test("expanded code activation opens full screen")
    func expandedCodeActivationOpensFullScreen() throws {
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .code(text: "struct App {}", language: .swift, startLine: 1, filePath: "App.swift"),
                copyCommandText: "read App.swift",
                copyOutputText: "struct App {}",
                toolNamePrefix: "read",
                isExpanded: true
            ),
            host: host,
            activate: { $0.performExpandedActivation() }
        )
        #expect(host.presentedViewController == nil)
        guard case .code(let text, _, let filePath, _) = opened.payload.content else {
            Issue.record("Expected code reader payload")
            return
        }
        #expect(text.contains("struct App"))
        #expect(filePath == "App.swift")
        harness.window.isHidden = true
    }

    @Test("expanded markdown activation opens full screen")
    func expandedMarkdownActivationOpensFullScreen() throws {
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .markdown(text: "# Header\n\nBody"),
                copyOutputText: "# Header\n\nBody",
                toolNamePrefix: "read",
                isExpanded: true
            ),
            host: host,
            activate: { $0.performExpandedActivation() }
        )
        #expect(host.presentedViewController == nil)
        guard case .markdown(let text, _, _, _, _) = opened.payload.content else {
            Issue.record("Expected markdown reader payload")
            return
        }
        #expect(text.contains("# Header"))
        harness.window.isHidden = true
    }

    @Test("thinking overflow activation does not pageSheet-present")
    func thinkingOverflowActivationOpensReaderWithoutPresenting() throws {
        let harness = makeHostHarness()
        let host = harness.host
        var opened: ChatReaderPayload?
        var configuration = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: Array(repeating: "line", count: 320).joined(separator: "\n")
        )
        configuration.openFullScreen = { opened = $0 }
        let view = ThinkingTimelineRowContentView(configuration: configuration)
        host.view.addSubview(view)
        _ = fittedTimelineSize(for: view, width: 360)
        host.view.layoutIfNeeded()

        view.showFullScreen()

        #expect(host.presentedViewController == nil)
        let payload = try #require(opened)
        guard case .document(let content, _) = payload.kind else {
            Issue.record("Expected document reader payload")
            harness.window.isHidden = true
            return
        }
        guard case .thinking = content else {
            Issue.record("Expected thinking reader payload")
            harness.window.isHidden = true
            return
        }
        harness.window.isHidden = true
    }

    @Test("collapsed image activation does not pageSheet-present")
    func collapsedImageActivationOpensReaderWithoutPresenting() throws {
        let harness = makeHostHarness()
        let host = harness.host
        let image = try #require(Self.makeTestPNG())
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                collapsedImageBase64: image.pngData()?.base64EncodedString(),
                collapsedImageMimeType: "image/png",
                isExpanded: false
            ),
            host: host,
            activate: { view in
                #expect(view.presentCollapsedImagePreviewIfAvailable())
            }
        )
        #expect(host.presentedViewController == nil)
        guard case .image = opened.payload.kind else {
            Issue.record("Expected image reader payload")
            harness.window.isHidden = true
            return
        }
        harness.window.isHidden = true
    }

    @Test("chat reader destination uses embedded back chrome")
    func chatReaderDestinationUsesEmbeddedBackChrome() throws {
        let store = ChatReaderPayloadStore()
        let target = store.store(
            ChatReaderPayload(content: .plainText(content: "note", filePath: "note.txt"))
        )
        #expect(store.payload(for: target.id) != nil)

        forgetSharedScopedLockFlags()
        let reader = ChatReaderViewController(target: target, store: store, navigation: SceneNavigation())
        reader.loadViewIfNeeded()
        let controller = try #require(reader.page as? FullScreenCodeViewController)
        controller.loadViewIfNeeded()
        let navigation = try #require(controller.children.first as? UINavigationController)
        let leave = try #require(navigation.topViewController?.navigationItem.leftBarButtonItem)
        // One id in every mode; the label tells the modes apart (a sheet says Done).
        #expect(leave.accessibilityIdentifier == "fullScreen.code.close")
        #expect(leave.accessibilityLabel == FullScreenViewerNavigationChrome.DismissMode.embedded.accessibilityLabel)
    }

    @Test("chat reader image destination uses embedded back chrome")
    func chatReaderImageDestinationUsesEmbeddedBackChrome() throws {
        let image = try #require(Self.makeTestPNG())
        let store = ChatReaderPayloadStore()
        let target = store.store(.image(image))
        forgetSharedScopedLockFlags()
        let reader = ChatReaderViewController(target: target, store: store, navigation: SceneNavigation())
        reader.loadViewIfNeeded()
        let navigation = try #require(reader.page as? UINavigationController)
        let imageController = try #require(navigation.topViewController as? FullScreenImageViewController)
        imageController.loadViewIfNeeded()
        #expect(
            imageController.navigationItem.leftBarButtonItem?.accessibilityIdentifier
                == "fullscreen-image.back"
        )
        #expect(store.payload(for: target.id) != nil)
    }

    @Test("expanded large markdown activation opens full screen")
    func expandedLargeMarkdownActivationOpensFullScreen() throws {
        let denseParagraph = String(
            repeating: "Dense markdown body with **strong**, *emphasis*, and `inline code`. ",
            count: 128
        )
        let largeMarkdown = (0..<8).map { index in
            "## Section \(index)\n\n\(denseParagraph)"
        }.joined(separator: "\n\n")
        #expect(largeMarkdown.utf8.count > 64 * 1024)

        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .markdown(text: largeMarkdown),
                copyOutputText: largeMarkdown,
                toolNamePrefix: "web_fetch",
                isExpanded: true
            ),
            host: host,
            activate: { $0.performExpandedActivation() }
        )
        #expect(host.presentedViewController == nil)
        guard case .markdown(let text, _, _, _, _) = opened.payload.content else {
            Issue.record("Expected markdown reader payload")
            return
        }
        #expect(text.utf8.count > 64 * 1024)
        harness.window.isHidden = true
    }

    @Test("streaming markdown full screen content carries markdown render hint")
    func streamingMarkdownFullScreenContentCarriesMarkdownRenderHint() throws {
        let markdown = "# Streaming plan\n\nBody"
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .markdown(text: markdown),
            copyOutputText: markdown,
            toolNamePrefix: "write",
            isExpanded: true,
            isDone: false
        )
        let interactionPolicy = ToolTimelineRowInteractionPolicy.forExpandedContent(
            .markdown(text: markdown),
            isDone: false
        )
        // The row opens its reader on the trace the timeline feeds (`openFullScreenTraces`).
        let sourceTrace = ReaderTrace(
            try #require(ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
                configuration: configuration,
                outputCopyText: configuration.copyOutputText
            )),
            isNews: SourceSnapshot.isNews
        )

        let fullScreenContent = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            interactionPolicy: interactionPolicy,
            terminalTrace: nil,
            sourceTrace: sourceTrace
        )

        guard case .liveSource(let openedTrace, _) = fullScreenContent else {
            Issue.record("Expected .liveSource for streaming markdown content")
            return
        }
        #expect(openedTrace === sourceTrace)
        let snapshot = openedTrace.snapshot
        guard case .markdown(let content, _, _, _, _)? = snapshot.finalContent else {
            Issue.record("Expected streaming markdown to carry a markdown render hint")
            return
        }
        #expect(content == markdown)
        #expect(!snapshot.isDone)
    }

    @Test("done markdown full screen content keeps tool file path")
    func doneMarkdownFullScreenContentKeepsToolFilePath() throws {
        let path = ".internal/reports/design-fixes-2026-09-07/motion/REPORT.md"
        let body = "[[.internal/reports/design-fixes-2026-09-07/motion/env-off-beta.png|env-off-beta]]"
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .markdown(text: body, filePath: path),
            copyOutputText: body,
            toolNamePrefix: "read",
            isExpanded: true,
            isDone: true
        )
        configuration.resourceAccess = MarkdownResourceAccess(
            identity: .init(
                workspaceID: "workspace-1",
                serverBaseURL: URL(string: "https://example.test")
            ),
            fetchWorkspaceFile: served { _, _ in Data() }
        )

        let content = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: configuration,
            outputCopyText: body,
            terminalTrace: nil
        )

        guard case .markdown(let text, let filePath, let resourceAccess, _, _) = content else {
            Issue.record("Expected done markdown full-screen content, got \(String(describing: content))")
            return
        }
        #expect(text == body)
        #expect(filePath == path)
        #expect(resourceAccess.identity.workspaceID == "workspace-1")
        #expect(resourceAccess.identity.serverBaseURL?.absoluteString == "https://example.test")
    }

    @Test("streaming HTML full screen content carries HTML render hint")
    func streamingHTMLFullScreenContentCarriesHTMLRenderHint() throws {
        let html = "<h1>Streaming</h1>"
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .code(text: html, language: .html, startLine: 1, filePath: "report.html"),
            copyOutputText: html,
            toolNamePrefix: "write",
            isExpanded: true,
            isDone: false
        )
        let interactionPolicy = ToolTimelineRowInteractionPolicy.forExpandedContent(
            .code(text: html, language: .html, startLine: 1, filePath: "report.html"),
            isDone: false
        )
        // The row opens its reader on the trace the timeline feeds (`openFullScreenTraces`).
        let sourceTrace = ReaderTrace(
            try #require(ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
                configuration: configuration,
                outputCopyText: configuration.copyOutputText
            )),
            isNews: SourceSnapshot.isNews
        )

        let fullScreenContent = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            interactionPolicy: interactionPolicy,
            terminalTrace: nil,
            sourceTrace: sourceTrace
        )

        guard case .liveSource(let openedTrace, _) = fullScreenContent else {
            Issue.record("Expected .liveSource for streaming HTML content")
            return
        }
        #expect(openedTrace === sourceTrace)
        let snapshot = openedTrace.snapshot
        guard case .html(let content, let filePath, _)? = snapshot.finalContent else {
            Issue.record("Expected streaming HTML to carry an HTML render hint")
            return
        }
        #expect(content == html)
        #expect(filePath == "report.html")
        #expect(!snapshot.isDone)
    }

    @Test("done delimited table full screen content uses the table viewer")
    func doneDelimitedTableFullScreenContentUsesTableViewer() throws {
        let csv = "date,route\n2026-09-01,Lake"
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .document(.delimitedTable(text: csv, filePath: "rides.csv")),
            copyOutputText: csv,
            toolNamePrefix: "write",
            isExpanded: true,
            isDone: true
        )

        let content = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: configuration,
            outputCopyText: csv,
            terminalTrace: nil
        )

        guard case .document(let table) = content, table.format == .csv else {
            Issue.record("Expected delimited-table full-screen content, got \(String(describing: content))")
            return
        }
        #expect(table.text == csv)
        #expect(table.filePath == "rides.csv")
    }

    @Test("expanded delimited table activation opens full screen")
    func expandedDelimitedTableActivationOpensFullScreen() throws {
        let csv = "date,route\n2026-09-01,Lake"
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .document(.delimitedTable(text: csv, filePath: "rides.csv")),
                copyOutputText: csv,
                toolNamePrefix: "write",
                isExpanded: true
            ),
            host: host,
            activate: { view in
                #expect(view.expandedTapCopyGestureEnabledForTesting)
                view.performExpandedActivation()
            }
        )
        #expect(host.presentedViewController == nil)
        guard case .document(let table) = opened.payload.content, table.format == .csv else {
            Issue.record("Expected delimited-table reader payload")
            return
        }
        #expect(table.text == csv)
        #expect(table.filePath == "rides.csv")
        harness.window.isHidden = true
    }

    @Test("expanded text activation opens full screen")
    func expandedTextActivationOpensFullScreen() throws {
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .text(text: "Saved to journal: 2026-03-07.md", language: nil),
                copyOutputText: "Saved to journal: 2026-03-07.md",
                toolNamePrefix: "recall",
                isExpanded: true
            ),
            host: host,
            activate: { $0.performExpandedActivation() }
        )
        #expect(host.presentedViewController == nil)
        harness.window.isHidden = true
    }

    @Test("expanded edit diff shows highlighted lines in the full-screen body")
    func expandedEditDiffShowsVisibleFullScreenBody() async throws {
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        let lines = [
            DiffLine(kind: .removed, text: "let value = 1", oldLineNumber: 1, newLineNumber: nil),
            DiffLine(kind: .added, text: "let value = 2", oldLineNumber: nil, newLineNumber: 1),
            DiffLine(kind: .added, text: "let extra = 3", oldLineNumber: nil, newLineNumber: 2),
        ]
        let harness = makeHostHarness()
        let host = harness.host
        let opened = try activateReader(
            configuration: makeTimelineToolConfiguration(
                expandedContent: .diff(
                    lines: lines,
                    path: "/Users/example/workspace/oppi/clients/apple/scripts/sim-slim.sh"
                ),
                copyOutputText: DiffEngine.formatUnified(lines),
                toolNamePrefix: "edit",
                editAdded: 2,
                editRemoved: 1,
                isExpanded: true,
                isDone: true
            ),
            host: host,
            activate: { $0.performExpandedActivation() }
        )
        #expect(host.presentedViewController == nil)

        let presented = FullScreenCodeViewController(
            content: opened.payload.content,
            presentationMode: .embedded(onDismiss: {})
        )
        host.present(presented, animated: false)
        presented.loadViewIfNeeded()
        presented.view.frame = host.view.bounds
        presented.view.layoutIfNeeded()
        let body = try #require(presented.installedBodyViewForTesting as? NativeFullScreenDiffBody)
        let textView = try #require(timelineAllTextViews(in: body).first)

        let visible = await waitForMainActorCondition(timeout: .seconds(2)) {
            presented.view.layoutIfNeeded()
            body.layoutIfNeeded()
            textView.layoutIfNeeded()
            let rendered = timelineRenderedText(of: textView)
            let visibleFrame = textView.convert(textView.bounds, to: presented.view)
                .intersection(presented.view.bounds)
            return rendered.contains("let value = 2")
                && (rendered.contains("let value = 1") || rendered.contains("- let value = 1"))
                && textView.bounds.width > 100
                && textView.bounds.height > 40
                && visibleFrame.width > 100
                && visibleFrame.height > 40
        }
        #expect(visible)

        host.dismiss(animated: false)
        harness.window.isHidden = true
    }

    @Test("payload holder keeps a valid document after the store drops it")
    func payloadHolderKeepsValidDocumentAfterStoreDrop() {
        let store = ChatReaderPayloadStore()
        let holder = ChatReaderPayloadHolder()
        let target = store.store(Self.makeEditDiffReaderPayload())

        guard case .diff(let first) = holder.resolve(from: store, target: target)?.content else {
            Issue.record("Expected held diff payload")
            return
        }
        #expect(first.copyText.contains("let value = 2"))

        store.remove(target)
        #expect(store.payload(for: target.id) == nil)

        guard case .diff(let held) = holder.resolve(from: store, target: target)?.content else {
            Issue.record("Empty path after a valid payload store miss")
            return
        }
        #expect(held.copyText.contains("let value = 2"))
        #expect(held.lines.contains(where: { $0.text == "let extra = 3" }))
    }

    @Test("hosted destination shows a stored diff instead of empty chrome")
    func hostedDestinationShowsStoredDiffInsteadOfEmptyChrome() async throws {
        forgetSharedScopedLockFlags()
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        let payload = Self.makeEditDiffReaderPayload()
        let host = try makeHostedChatReader(payload: payload)
        defer { host.window.isHidden = true }

        let visible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
        }
        #expect(visible, "valid stored diff payload must render in the hosted destination")
        #expect(!chatReaderShowsUnavailableChrome(in: host.controller.view))
    }

    @Test("hosted destination keeps a valid diff after the store drops the payload")
    func hostedDestinationKeepsValidDiffAfterStoreDrop() async throws {
        forgetSharedScopedLockFlags()
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        let payload = Self.makeEditDiffReaderPayload()
        let host = try makeHostedChatReader(payload: payload)
        defer { host.window.isHidden = true }

        let visible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
        }
        #expect(visible, "valid stored diff payload must render before the store miss")

        host.store.remove(host.target)
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()

        let stillVisible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
                && !chatReaderShowsUnavailableChrome(in: host.controller.view)
        }
        #expect(stillVisible, "empty chrome after a valid payload store miss is a bug")
    }

    @Test("hosted destination keeps a valid markdown document after the store drops the payload")
    func hostedDestinationKeepsValidMarkdownAfterStoreDrop() async throws {
        forgetSharedScopedLockFlags()
        let markdown = """
        # Build 50 changelog

        Full-screen readers must keep their document body even if the
        navigation payload store is cleared after open.
        """
        let host = try makeHostedChatReader(
            payload: ChatReaderPayload(
                content: .markdown(
                    content: markdown,
                    filePath: ".internal/release-notes/testflight-build-50-changelog.md"
                )
            )
        )
        defer { host.window.isHidden = true }

        let visible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsMarkdownBody(in: host.controller.view, containing: "Build 50 changelog")
        }
        #expect(visible, "valid stored markdown payload must render before the store miss")

        host.store.remove(host.target)
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()

        let stillVisible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsMarkdownBody(in: host.controller.view, containing: "Build 50 changelog")
                && !chatReaderShowsUnavailableChrome(in: host.controller.view)
        }
        #expect(stillVisible, "empty chrome after a valid document payload store miss is a bug")
    }

    @Test("production activate-to-navigation keeps the diff across a stacked store miss")
    func productionActivateToNavigationKeepsDiffAcrossStackedStoreMiss() async throws {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }
        forgetSharedScopedLockFlags()
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        // At 39db5c7b9 the reader re-queried store.payload(for:) on every
        // render, so a covering disappear that dropped the store entry left empty chrome.
        let host = try makeProductionChatReaderStack()
        defer { host.window.isHidden = true }

        let target = try activateProductionDiffReader(on: host)
        #expect(host.navigation.containsChatReader(target))
        #expect(host.store.payload(for: target.id) != nil)
        #expect(host.controller.presentedViewController == nil)

        let visible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
        }
        #expect(visible, "timeline activate must push a visible reader")

        host.store.remove(target)
        #expect(host.navigation.containsChatReader(target), "store-miss must not pop the stacked reader")
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()

        let stillVisible = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
                && !chatReaderShowsUnavailableChrome(in: host.controller.view)
        }
        #expect(stillVisible, "covering store-miss while still stacked must not blank the on-screen reader")
    }

    @Test("true navigation pop releases the store and covering keeps a stacked payload")
    func trueNavigationPopReleasesStoreAndCoveringKeepsStackedPayload() async throws {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }
        forgetSharedScopedLockFlags()
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        let host = try makeProductionChatReaderStack()
        defer { host.window.isHidden = true }

        let first = try activateProductionDiffReader(on: host)
        let appeared = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return chatReaderShowsDiffBody(in: host.controller.view, containing: "let value = 2")
        }
        #expect(appeared)
        #expect(host.store.payload(for: first.id) != nil)

        let second = host.store.store(
            ChatReaderPayload(content: .plainText(content: "cover", filePath: "cover.txt")),
            retaining: host.navigation.containsChatReader
        )
        host.navigation.open(.page(.chatReader(second)))
        // The covering reader must reach the screen, so the first one really disappears.
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { Self.shellShows(screens: 3, in: host) })

        let coveringKept = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return host.store.payload(for: first.id) != nil
                && host.store.payload(for: second.id) != nil
                && host.navigation.containsChatReader(first)
                && host.navigation.containsChatReader(second)
        }
        #expect(coveringKept, "covering disappear must not release a still-stacked payload")

        host.navigation.popShownStack(toDepth: host.navigation.workspaceStackRouteElements.count - 1)
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()

        let secondReleased = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return host.store.payload(for: second.id) == nil
                && host.store.payload(for: first.id) != nil
                && !host.navigation.containsChatReader(second)
                && host.navigation.containsChatReader(first)
        }
        #expect(secondReleased, "true pop must release the popped payload and keep the stacked one")

        host.navigation.popShownStack(toDepth: host.navigation.workspaceStackRouteElements.count - 1)
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()

        let firstReleased = await waitForMainActorCondition(timeout: .seconds(2)) {
            host.controller.view.layoutIfNeeded()
            return host.store.payload(for: first.id) == nil
                && !host.navigation.containsChatReader(first)
        }
        #expect(firstReleased, "true pop of the last reader must release its store entry")
    }

    @Test("Back from the reader releases its payload once app navigation follows the pop")
    func backFromReaderReleasesItsPayload() async throws {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }
        forgetSharedScopedLockFlags()
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .diff) }

        let host = try makeProductionChatReaderStack()
        defer { host.window.isHidden = true }

        let target = try activateProductionDiffReader(on: host)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { Self.shellShows(screens: 2, in: host) })
        let stack = try #require(Self.shellStack(in: host.controller))
        let reader = try #require(stack.topViewController as? ChatReaderViewController)
        #expect(host.store.payload(for: target.id) != nil)

        Router.finish(reader)

        let released = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.store.payload(for: target.id) == nil && !host.navigation.containsChatReader(target)
        }
        #expect(released, "Back left the reader's payload in the store")
    }

    @Test("ANSI text keeps display styling in full screen while copy stays plain")
    func ansiTextFullScreenPreservesDisplayPayload() throws {
        let formatted = "\u{001B}[1m$\u{001B}[0m oppi status\n\u{001B}[32mPaired\u{001B}[0m"
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .text(text: formatted, language: nil),
            copyOutputText: ANSIParser.strip(formatted),
            toolNamePrefix: "oppi",
            isExpanded: true
        )

        let terminalTrace = ReaderTrace(
            TerminalSnapshot(output: ANSIParser.strip(formatted), command: nil, isDone: true),
            isNews: TerminalSnapshot.isNews
        )
        let fullScreenContent = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            terminalTrace: terminalTrace
        )

        guard let fullScreenContent else {
            Issue.record("Expected ANSI text full-screen content")
            return
        }
        guard case .terminal(let rendered, _, let trace, _) = fullScreenContent else {
            Issue.record("Expected terminal full-screen content")
            return
        }
        #expect(rendered == formatted)
        #expect(trace == nil)
        #expect(configuration.copyOutputText == ANSIParser.strip(formatted))
    }

    @Test("streaming ANSI text stays terminal-formatted with its display stream")
    func streamingANSITextPreservesTerminalDisplay() throws {
        let formatted = "\u{001B}[1m$\u{001B}[0m oppi status\n\u{001B}[32mPaired\u{001B}[0m"
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .text(text: formatted, language: nil),
            copyOutputText: ANSIParser.strip(formatted),
            toolNamePrefix: "oppi",
            isExpanded: true,
            isDone: false
        )
        let interactionPolicy = ToolTimelineRowInteractionPolicy.forExpandedContent(
            .text(text: formatted, language: nil),
            isDone: false
        )
        let terminalTrace = ReaderTrace(
            TerminalSnapshot(output: formatted, command: nil, isDone: false),
            isNews: TerminalSnapshot.isNews
        )

        let fullScreenContent = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            interactionPolicy: interactionPolicy,
            terminalTrace: terminalTrace,
            sourceTrace: nil
        )

        guard case .terminal(let rendered, _, let trace, _) = fullScreenContent else {
            Issue.record("Expected streaming ANSI text to use terminal full-screen content")
            return
        }
        #expect(rendered == formatted)
        #expect(trace?.snapshot.output == formatted)
    }

    @Test("streaming file-like tools use live source full screen content")
    func streamingFileLikeToolsUseLiveSourceFullScreenContent() throws {
        let configuration = makeTimelineToolConfiguration(
            expandedContent: .code(
                text: "let draft = 1",
                language: .swift,
                startLine: 1,
                filePath: "Draft.swift"
            ),
            copyOutputText: "let draft = 1",
            toolNamePrefix: "write",
            isExpanded: true,
            isDone: false
        )
        let interactionPolicy = ToolTimelineRowInteractionPolicy.forExpandedContent(
            .code(text: "let draft = 1", language: .swift, startLine: 1, filePath: "Draft.swift"), isDone: false
        )
        // The row opens its reader on the trace the timeline feeds (`openFullScreenTraces`).
        let sourceTrace = ReaderTrace(
            try #require(ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
                configuration: configuration,
                outputCopyText: configuration.copyOutputText
            )),
            isNews: SourceSnapshot.isNews
        )

        let fullScreenContent = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: configuration,
            outputCopyText: configuration.copyOutputText,
            interactionPolicy: interactionPolicy,
            terminalTrace: nil,
            sourceTrace: sourceTrace
        )

        guard case .liveSource(let openedTrace, _) = fullScreenContent else {
            Issue.record("Expected .liveSource for streaming file-like content")
            return
        }
        #expect(openedTrace === sourceTrace)
        let snapshot = openedTrace.snapshot
        #expect(snapshot.text == "let draft = 1")
        #expect(snapshot.filePath == "Draft.swift")
        #expect(!snapshot.isDone)
    }

    private static func makeTestPNG() -> UIImage? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2))
        return renderer.image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }

    private func makeHostHarness() -> HostHarness {
        let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
        } else {
            fatalError("Missing UIWindowScene for ToolTimelineRowFullScreenActivationTests")
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.loadViewIfNeeded()
        return HostHarness(window: window, host: host)
    }

    private struct HostedChatReader {
        let window: UIWindow
        let controller: UINavigationController
        let store: ChatReaderPayloadStore
        let target: ChatReaderNavTarget
    }

    /// The app's workspace shell; reader routes push onto its UIKit stack.
    private struct ProductionChatReaderHost {
        let window: UIWindow
        let controller: UIViewController
        let store: ChatReaderPayloadStore
        let navigation: SceneNavigation
    }

    private static func makeEditDiffReaderPayload() -> ChatReaderPayload {
        let lines = [
            DiffLine(kind: .removed, text: "let value = 1", oldLineNumber: 1, newLineNumber: nil),
            DiffLine(kind: .added, text: "let value = 2", oldLineNumber: nil, newLineNumber: 1),
            DiffLine(kind: .added, text: "let extra = 3", oldLineNumber: nil, newLineNumber: 2),
        ]
        return ChatReaderPayload(
            content: .diff(
                ToolDiffDocument(
                    lines: lines,
                    filePath: "App.swift",
                    copyText: DiffEngine.formatUnified(lines)
                )
            )
        )
    }

    private func makeHostedChatReader(payload: ChatReaderPayload) throws -> HostedChatReader {
        let store = ChatReaderPayloadStore()
        let navigation = SceneNavigation()
        navigation.open(.chat(WorkspaceSessionNavTarget(serverId: "server-1", sessionId: "session-1")))
        let target = store.store(payload)
        navigation.open(.page(.chatReader(target)))

        let controller = UINavigationController(rootViewController: UIViewController())
        controller.pushViewController(
            ChatReaderViewController(target: target, store: store, navigation: navigation),
            animated: false
        )
        let harness = makeHostHarness()
        harness.window.rootViewController = controller
        controller.view.frame = harness.window.bounds
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()
        return HostedChatReader(
            window: harness.window,
            controller: controller,
            store: store,
            target: target
        )
    }

    /// The shell's stack shows `screens` (inbox included) with no transition in flight.
    private static func shellShows(screens: Int, in host: ProductionChatReaderHost) -> Bool {
        guard let stack = shellStack(in: host.controller) else { return false }
        return stack.transitionCoordinator == nil && stack.viewControllers.count == screens
    }

    private static func shellStack(in controller: UIViewController) -> ShellNavigationController? {
        (controller as? ShellNavigationController) ?? controller.children.lazy.compactMap(shellStack(in:)).first
    }

    private func makeProductionChatReaderStack() throws -> ProductionChatReaderHost {
        let root = makeTestAppRoot()
        let controller = WorkspaceShellController(root: root)
        let harness = makeHostHarness()
        harness.window.rootViewController = controller
        controller.view.frame = harness.window.bounds
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()
        return ProductionChatReaderHost(
            window: harness.window,
            controller: controller,
            store: root.chatReaderPayloadStore,
            navigation: root.navigation
        )
    }

    private func activateProductionDiffReader(
        on host: ProductionChatReaderHost
    ) throws -> ChatReaderNavTarget {
        let payload = Self.makeEditDiffReaderPayload()
        let document = try #require({
            if case .diff(let document) = payload.content { return document }
            return nil
        }())
        var openedTarget: ChatReaderNavTarget?
        var configuration = makeTimelineToolConfiguration(
            expandedContent: .diff(lines: document.lines, path: document.filePath),
            copyOutputText: document.copyText,
            toolNamePrefix: "edit",
            editAdded: 2,
            editRemoved: 1,
            isExpanded: true,
            isDone: true
        )
        configuration.openFullScreen = { payload in
            let target = host.store.store(payload, retaining: host.navigation.containsChatReader)
            openedTarget = target
            host.navigation.open(.page(.chatReader(target)))
        }
        let view = ToolTimelineRowContentView(configuration: configuration)
        host.controller.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 2000, width: 390, height: 200)
        host.controller.view.layoutIfNeeded()
        view.performExpandedActivation()
        view.removeFromSuperview()
        host.controller.view.setNeedsLayout()
        host.controller.view.layoutIfNeeded()
        return try #require(openedTarget)
    }

    private func chatReaderShowsUnavailableChrome(in root: UIView) -> Bool {
        let needles = ["Unable to Open", "This reader is no longer available."]
        return timelineAllLabels(in: root).contains { label in
            let text = timelineRenderedText(of: label)
            return needles.contains { text.contains($0) }
        }
    }

    private func chatReaderShowsDiffBody(in root: UIView, containing needle: String) -> Bool {
        guard let body = timelineFirstView(ofType: NativeFullScreenDiffBody.self, in: root) else {
            return false
        }
        return timelineAllTextViews(in: body).contains {
            timelineRenderedText(of: $0).contains(needle)
        }
    }

    private func chatReaderShowsMarkdownBody(in root: UIView, containing needle: String) -> Bool {
        let markdownBody = timelineFirstView(ofType: NativeFullScreenMarkdownBody.self, in: root)
        let searchRoot = markdownBody ?? root
        let hasNeedle = timelineAllViews(in: searchRoot).contains { view in
            timelineRenderedText(of: view).contains(needle)
        }
        return markdownBody != nil && hasNeedle
    }

    @Test("lookup from presenter finds install on a descendant collection view")
    func lookupFromPresenterFindsDescendantInstall() {
        let harness = makeHostHarness()
        var opened: ChatReaderPayload?
        let collection = UICollectionView(
            frame: harness.host.view.bounds,
            collectionViewLayout: UICollectionViewFlowLayout()
        )
        harness.host.view.addSubview(collection)
        ChatReaderOpenLookup.install({ opened = $0 }, on: collection)

        let didOpen = ChatReaderOpenLookup.open(
            ChatReaderPayload(content: .plainText(content: "note", filePath: "note.txt")),
            from: harness.host
        )

        #expect(didOpen)
        #expect(opened != nil)
        #expect(harness.host.presentedViewController == nil)
        harness.window.isHidden = true
    }

    @Test("payload store evicts removed and cleared targets")
    func payloadStoreEvictsRemovedTargets() {
        let store = ChatReaderPayloadStore()
        let first = store.store(ChatReaderPayload(content: .plainText(content: "a", filePath: "a.txt")))
        let second = store.store(ChatReaderPayload(content: .plainText(content: "b", filePath: "b.txt")))
        #expect(store.payload(for: first.id) != nil)
        #expect(store.payload(for: second.id) != nil)

        store.remove(first)
        #expect(store.payload(for: first.id) == nil)
        #expect(store.payload(for: second.id) != nil)

        store.removeAll()
        #expect(store.payload(for: second.id) == nil)
    }

    @Test("lookup from a presented controller does not steal a chat descendant install")
    func lookupFromPresentedControllerDoesNotStealChatInstall() {
        let harness = makeHostHarness()
        var opened: ChatReaderPayload?
        let collection = UICollectionView(
            frame: harness.host.view.bounds,
            collectionViewLayout: UICollectionViewFlowLayout()
        )
        harness.host.view.addSubview(collection)
        ChatReaderOpenLookup.install({ opened = $0 }, on: collection)

        let presented = UIViewController()
        harness.host.present(presented, animated: false)
        let didOpen = ChatReaderOpenLookup.open(
            ChatReaderPayload(content: .plainText(content: "note", filePath: "note.txt")),
            from: presented
        )

        #expect(!didOpen)
        #expect(opened == nil)
        harness.host.dismiss(animated: false)
        harness.window.isHidden = true
    }

    @Test("HTML tool rows pass their folder page context to full screen and stay entry-only without a file path")
    func htmlToolRowsPassFolderPageContextWhenFilePathPresent() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("oppi-tool-html-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try Data("export const label = 'sibling-ok';".utf8).write(to: folder.appendingPathComponent("helper.js"))

        var requestedPaths: [String] = []
        let factory: (String) -> SandboxWebPageContext? = { path in
            requestedPaths.append(path)
            let (_, fileName) = SandboxWebPathConfinement.splitDirectoryAndFileName(for: path)
            return SandboxWebPageContext(
                pageSource: FixtureFolderPageSource(rootURL: folder),
                entryRelativePath: fileName
            )
        }

        // Completed read/write HTML tool row with file path gets its folder page context.
        var readConfig = makeTimelineToolConfiguration(
            expandedContent: .code(text: "<h1>Demo</h1>", language: .html, startLine: 1, filePath: "demo/index.html"),
            copyOutputText: "<h1>Demo</h1>",
            toolNamePrefix: "read",
            isExpanded: true
        )
        readConfig.makeHTMLPageContext = factory
        let staticContent = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: readConfig,
            outputCopyText: readConfig.copyOutputText,
            terminalTrace: nil
        )
        guard case .html(_, let staticPath, let staticCtx?) = staticContent else {
            Issue.record("Expected hosted .html full-screen content with pageContext")
            return
        }
        #expect(staticPath == "demo/index.html")
        #expect(staticCtx.entryRelativePath == "index.html")
        let (bytes, _) = try await staticCtx.pageSource.read(relativePath: "helper.js")
        #expect(String(decoding: bytes, as: UTF8.self) == "export const label = 'sibling-ok';")

        // Streaming HTML tool row carries pageContext in its liveSourceSnapshot.
        var streamingConfig = makeTimelineToolConfiguration(
            expandedContent: .code(text: "<h1>Live</h1>", language: .html, startLine: 1, filePath: "demo/live.html"),
            copyOutputText: "<h1>Live</h1>",
            toolNamePrefix: "write",
            isExpanded: true,
            isDone: false
        )
        streamingConfig.makeHTMLPageContext = factory
        let liveSnapshot = try #require(ToolTimelineRowFullScreenSupport.liveSourceSnapshot(
            configuration: streamingConfig,
            outputCopyText: streamingConfig.copyOutputText
        ))
        guard case .html(_, let livePath, let liveCtx?)? = liveSnapshot.finalContent else {
            Issue.record("Expected streaming HTML snapshot to carry pageContext")
            return
        }
        #expect(livePath == "demo/live.html")
        #expect(liveCtx.entryRelativePath == "live.html")

        // HTML tool output without a file path stays entry-only (nil pageContext).
        let beforeUnnamed = requestedPaths.count
        var unnamedConfig = makeTimelineToolConfiguration(
            expandedContent: .code(text: "<p>snippet</p>", language: .html, startLine: 1, filePath: nil),
            copyOutputText: "<p>snippet</p>",
            isExpanded: true
        )
        unnamedConfig.makeHTMLPageContext = factory
        guard case .html(_, nil, nil) = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: unnamedConfig,
            outputCopyText: unnamedConfig.copyOutputText,
            terminalTrace: nil
        ) else {
            Issue.record("Expected unnamed HTML tool output to stay entry-only")
            return
        }
        #expect(requestedPaths.count == beforeUnnamed)

        // Edit diff of an .html file attaches htmlPageContext so Render and Share keep its folder.
        var editHTMLConfig = makeTimelineToolConfiguration(
            expandedContent: .diff(
                lines: [DiffLine(kind: .added, text: "<h1>Edited</h1>", oldLineNumber: nil, newLineNumber: 1)],
                path: "demo/edited.html"
            ),
            copyOutputText: "+<h1>Edited</h1>",
            toolNamePrefix: "edit",
            isExpanded: true
        )
        editHTMLConfig.makeHTMLPageContext = factory
        let diffContent = try #require(ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: editHTMLConfig,
            outputCopyText: editHTMLConfig.copyOutputText,
            terminalTrace: nil
        ))
        guard case .html(_, let renderedPath, let renderedCtx?)? = diffContent.sourceContent(completeRaw: nil) else {
            Issue.record("Expected HTML diff Render toggle to carry pageContext")
            return
        }
        #expect(renderedPath == "demo/edited.html")
        #expect(renderedCtx.entryRelativePath == "edited.html")
        // Share stays a patch: the new side is a fragment, never saved under the page's name.
        guard case .plainText(let patch, let patchName)? = diffContent.shareableContent(showingSource: true, completeRaw: nil) else {
            Issue.record("Expected rendered HTML diff Share payload to stay a .diff patch")
            return
        }
        #expect(patch == "+<h1>Edited</h1>")
        #expect(patchName == "edited.diff")

        // Edit diff of a non-HTML file does not request an HTML page context.
        let beforeSwift = requestedPaths.count
        var editSwiftConfig = makeTimelineToolConfiguration(
            expandedContent: .diff(
                lines: [DiffLine(kind: .added, text: "let x = 1", oldLineNumber: nil, newLineNumber: 1)],
                path: "Sources/App.swift"
            ),
            copyOutputText: "+let x = 1",
            toolNamePrefix: "edit",
            isExpanded: true
        )
        editSwiftConfig.makeHTMLPageContext = factory
        guard case .diff(let swiftDoc) = ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: editSwiftConfig,
            outputCopyText: editSwiftConfig.copyOutputText,
            terminalTrace: nil
        ) else {
            Issue.record("Expected diff content for Swift edit")
            return
        }
        #expect(swiftDoc.htmlPageContext == nil)
        #expect(requestedPaths.count == beforeSwift)
    }

    private struct ActivatedReader {
        let view: ToolTimelineRowContentView
        let payload: ChatReaderPayload
    }

    private func activateReader(
        configuration: ToolTimelineRowConfiguration,
        host: UIViewController,
        activate: (ToolTimelineRowContentView) -> Void
    ) throws -> ActivatedReader {
        var opened: ChatReaderPayload?
        var configuration = configuration
        configuration.openFullScreen = { opened = $0 }
        let view = ToolTimelineRowContentView(configuration: configuration)
        host.view.addSubview(view)
        view.frame = host.view.bounds
        host.view.layoutIfNeeded()
        activate(view)
        let payload = try #require(opened)
        return ActivatedReader(view: view, payload: payload)
    }
}
