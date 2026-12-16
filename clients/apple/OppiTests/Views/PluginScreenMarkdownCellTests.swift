import Foundation
import Testing
import UIKit
@testable import Oppi

/// A plugin page's `markdown` row reads its files again only when the page says they changed:
/// the same `rev` reads nothing, a new `rev` asks for each file, and another folder is another
/// document, read from there.
@MainActor
@Suite("Plugin screen markdown row")
struct PluginScreenMarkdownCellTests {
    private static let markdown = """
        ```vega-lite
        {"name": "load", "data": {"url": "./load.csv"}, "height": 100, "mark": "line", "encoding": {"x": {"field": "t", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}}}
        ```
        """

    /// The host files the row reads, by path.
    private final class HostFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []

        func read(_ path: String, holding held: FileVersion?) -> FileRead {
            lock.withLock { paths.append(path) }
            return testFileRead(Data("t,v\n1,2\n2,3\n".utf8), at: path, holding: held)
        }

        var reads: [String] { lock.withLock { paths } }
    }

    private func row(folder: String, rev: String) throws -> PluginScreenRow {
        let json: JSONValue = .object([
            "kind": .string("markdown"), "id": .string("doc"), "markdown": .string(Self.markdown),
            "folder": .string(folder), "rev": .string(rev),
        ])
        return try JSONDecoder().decode(PluginScreenRow.self, from: JSONEncoder().encode(json))
    }

    @Test func aRowReadsItsFilesAgainOnlyForANewRevOrFolder() async throws {
        let files = HostFiles()
        let access = MarkdownResourceAccess(identity: .init(serverID: "server-1"), fetchHostFile: { path, held in
            files.read(path, holding: held)
        })
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        defer { hideTestWindow(window) }
        window.addSubview(cell)
        window.makeKeyAndVisible()
        let first = "/tmp/screens/\(UUID().uuidString)"
        let configure = { (row: PluginScreenRow) in
            cell.configure(row, identifier: "screen.test.list.main.doc", access: access, themeID: .dark)
            cell.layoutIfNeeded()
        }
        let drawn = { timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == "vegaLite.chart.open.load" } }

        try configure(row(folder: first, rev: "1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { cell.layoutIfNeeded(); return drawn() }, "the chart draws")
        let settled = files.reads.count
        #expect(settled >= 1)

        // The page updated something else: the same folder and rev read nothing.
        try configure(row(folder: first, rev: "1"))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { files.reads.count == settled })

        // A new rev asks for the file again.
        try configure(row(folder: first, rev: "2"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { files.reads.count > settled }, "a new rev reads the file")
        #expect(files.reads.last == "\(first)/load.csv")

        // Another folder is another document: its file is read from there.
        let second = "/tmp/screens/\(UUID().uuidString)"
        try configure(row(folder: second, rev: "2"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { files.reads.contains("\(second)/load.csv") })
    }

    // MARK: - Drawer detail & Details page layout

    private func showScreen(page: String, title: String = "") throws -> (PluginScreenViewController, UIWindow) {
        ThemeRuntimeState.setThemeID(.dark)
        let screen = PluginScreenViewController(entry: "sample.drawer", page: page, title: title, root: makeTestAppRoot())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = .dark
        let nav = UINavigationController(rootViewController: screen)
        nav.overrideUserInterfaceStyle = .dark
        window.rootViewController = nav
        window.makeKeyAndVisible()
        return (screen, window)
    }

    private func settle(_ screen: PluginScreenViewController, until ready: @escaping () -> Bool = { true }) async {
        _ = await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.setNeedsUpdateProperties()
            screen.updatePropertiesIfNeeded()
            screen.view.window?.layoutIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return !screen.collectionView.visibleCells.isEmpty && ready()
        }
        // Allow coalesced layout invalidations (e.g. from AssistantMarkdownContentView.layoutSubviews)
        // one runloop pass to settle before reading final geometry or capturing a screenshot.
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        screen.view.window?.layoutIfNeeded()
        screen.collectionView.layoutIfNeeded()
    }

    private func drawerPageJSON() -> JSONValue {
        let resultMarkdown = """
            **Result**

            There are 17 `.ts` files directly inside `server/plugins/sample-module` (no files were edited): …

            - `adapters.test.ts` (12,022 B, 308 lines) — Verifies the adapter layer, configuration injection, and compatibility helpers across runtimes.
            - `pages.ts` (9,410 B, 260 lines) — Builds the generic drawer rows, summary status pills, and detail subpage sections without plugin-specific client branches.
            """
        let resumeMarkdown = """
            **Resume**

            ```bash
            cd /tmp/example-workspace/packages/sample-plugin-runner && runner-cli --resume 01234567-89ab-cdef-0123-456789abcdef --profile default
            ```
            """
        return .object([
            "title": .string("Sample Panes"),
            "sections": .array([
                .object([
                    "id": .string("panes"),
                    "rows": .array([
                        .object([
                            "kind": .string("item"),
                            "id": .string("pane-1"),
                            "title": .string("worker-ask"),
                            "symbol": .string("terminal"),
                            "subtitle": .string("worker · sample-repo"),
                            "status": .object(["text": .string("Needs you · Choose which file to inspect first"), "tone": .string("warning")]),
                            "push": .string("pane/pane-1"),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("ended"),
                    "header": .string("Ended"),
                    "collapsed": .bool(false),
                    "rows": .array([
                        .object([
                            "kind": .string("item"),
                            "id": .string("pane-2"),
                            "title": .string("worker-demo"),
                            "symbol": .string("terminal"),
                            "subtitle": .string("worker · sample-repo"),
                            "status": .object(["text": .string("Done · 1 m 7 s"), "tone": .string("success")]),
                            "detail": .array([
                                .object([
                                    "kind": .string("markdown"),
                                    "id": .string("pane-2.result"),
                                    "markdown": .string(resultMarkdown),
                                ]),
                                .object([
                                    "kind": .string("value"),
                                    "id": .string("pane-2.model"),
                                    "label": .string("Model"),
                                    "value": .string("Model Alpha · context 14%"),
                                ]),
                                .object([
                                    "kind": .string("item"),
                                    "id": .string("pane-2.details"),
                                    "title": .string("Details"),
                                    "symbol": .string("doc.text"),
                                    "push": .string("pane/pane-2"),
                                ]),
                                .object([
                                    "kind": .string("markdown"),
                                    "id": .string("pane-2.resume"),
                                    "markdown": .string(resumeMarkdown),
                                ]),
                            ]),
                        ]),
                        .object([
                            "kind": .string("button"),
                            "id": .string("clear-ended"),
                            "title": .string("Clear Ended"),
                            "action": .string("clear-ended"),
                        ]),
                    ]),
                ]),
            ]),
        ])
    }

    private func detailsPageJSON() -> JSONValue {
        let briefMarkdown = "List the `.ts` files directly inside `server/plugins/sample-module`, read each one in full, and write a short paragraph on what each does and what it imports; then say which file is largest. Do not edit files."
        let answerMarkdown = """
            There are 17 `.ts` files directly inside `server/plugins/sample-module` (no files were edited):

            - `adapters.test.ts` (12,022 B, 308 lines) — Tests the harness adapter layer and helper scripts: verifying settings injection, prompt flags, shell-quoted resume commands, and runtime compatibility.
            - `pages.ts` (9,410 B, 260 lines) — Builds the generic drawer rows, summary status pills, and detail subpage sections.
            """
        let resumeMarkdown = """
            **Resume**

            ```bash
            cd /tmp/example-workspace/packages/sample-plugin-runner && runner-cli --resume 01234567-89ab-cdef-0123-456789abcdef --profile default
            ```
            """
        return .object([
            "title": .string("worker-demo · Details"),
            "sections": .array([
                .object([
                    "id": .string("brief"),
                    "header": .string("Brief"),
                    "rows": .array([
                        .object([
                            "kind": .string("markdown"),
                            "id": .string("brief.body"),
                            "markdown": .string(briefMarkdown),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("summary"),
                    "rows": .array([
                        .object([
                            "kind": .string("value"),
                            "id": .string("result.took"),
                            "label": .string("Took"),
                            "value": .string("1 m 7 s"),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("turn-1"),
                    "header": .string("Turn 1"),
                    "rows": .array([
                        .object([
                            "kind": .string("text"),
                            "id": .string("turn-1.tools"),
                            "text": .string("Tools (23)\n• read_file\n• List TypeScript files (run_command)\n• read_file ×21"),
                            "style": .string("footnote"),
                        ]),
                        .object([
                            "kind": .string("markdown"),
                            "id": .string("turn-1.answer"),
                            "markdown": .string(answerMarkdown),
                        ]),
                        .object([
                            "kind": .string("text"),
                            "id": .string("turn-1.meta"),
                            "text": .string("12:14:00 UTC · 1 m 7 s · 7.5k in · 400 out"),
                            "style": .string("footnote"),
                            "tone": .string("secondary"),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("pane"),
                    "header": .string("Pane"),
                    "rows": .array([
                        .object([
                            "kind": .string("value"),
                            "id": .string("pane.command"),
                            "label": .string("Command"),
                            "value": .string("runner-cli --model alpha --profile default"),
                            "mono": .bool(true),
                        ]),
                        .object([
                            "kind": .string("value"),
                            "id": .string("pane.cwd"),
                            "label": .string("Directory"),
                            "value": .string("/tmp/example-workspace/packages/sample-plugin-runner"),
                            "mono": .bool(true),
                        ]),
                        .object([
                            "kind": .string("markdown"),
                            "id": .string("pane.resume"),
                            "markdown": .string(resumeMarkdown),
                        ]),
                    ]),
                ]),
            ]),
        ])
    }

    @Test("expanded markdown detail row sizes to full content on its card, aligns with sibling rows, indents bullets, and wraps code")
    func expandedMarkdownDetailRowLayout() async throws {
        let (screen, window) = try showScreen(page: "list")
        defer { hideTestWindow(window) }

        screen.receive(.value(watch: "w", value: drawerPageJSON()))
        await settle(screen) { screen.items(in: "ended") == ["pane-2", "clear-ended"] }

        let detailButton = try #require(
            screen.collectionView.visibleCells
                .flatMap { timelineAllViews(in: $0) }
                .compactMap { $0 as? UIButton }
                .first { $0.accessibilityIdentifier == "screen.sample.drawer.list.ended.pane-2.detail" }
        )
        detailButton.sendActions(for: .primaryActionTriggered)
        await settle(screen) { screen.items(in: "ended").count == 6 }

        let resultID = "screen.sample.drawer.list.ended.pane-2.result"
        let resumeID = "screen.sample.drawer.list.ended.pane-2.resume"
        let modelID = "screen.sample.drawer.list.ended.pane-2.model"

        let resultCell = try #require(
            screen.collectionView.visibleCells.compactMap { $0 as? PluginScreenMarkdownCell }.first { cell in
                timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == resultID }
            },
            "expected visible Result markdown cell"
        )
        let resultMarkdownView = try #require(
            timelineAllViews(in: resultCell).compactMap { $0 as? AssistantMarkdownContentView }.first {
                $0.accessibilityIdentifier == resultID
            }
        )
        let resultTextView = try #require(
            timelineAllViews(in: resultMarkdownView).compactMap { $0 as? BaselineSafeTextView }.first
        )
        let modelCell = try #require(
            screen.collectionView.visibleCells.compactMap { $0 as? UICollectionViewListCell }.first {
                $0.accessibilityIdentifier == modelID
            }
        )
        let parentButton = try #require(
            screen.collectionView.visibleCells
                .flatMap { timelineAllViews(in: $0) }
                .compactMap { $0 as? UIButton }
                .first { $0.accessibilityIdentifier == "screen.sample.drawer.list.ended.pane-2" }
        )
        let parentCell = try #require(screen.collectionView.visibleCells.first { parentButton.isDescendant(of: $0) })
        let parentTitle = try #require(
            timelineAllViews(in: parentCell).compactMap { $0 as? UILabel }.first { $0.text == "worker-demo" }
        )

        // 1. Height measurement: text view and cell must fit all lines without vertical clipping.
        let fittedTextHeight = ceil(
            resultTextView.sizeThatFits(CGSize(width: resultTextView.bounds.width, height: .greatestFiniteMagnitude)).height
        )
        #expect(
            resultTextView.bounds.height >= fittedTextHeight - 1,
            "Result text clipped: bounds.height \(resultTextView.bounds.height) < needed \(fittedTextHeight)"
        )
        let textRectInCell = resultTextView.convert(resultTextView.bounds, to: resultCell)
        #expect(
            textRectInCell.maxY <= resultCell.bounds.maxY + 0.5,
            "Result text overflows cell: maxY \(textRectInCell.maxY) > cell height \(resultCell.bounds.height)"
        )

        // 2. On-card styling & alignment: sits on the same card surface and aligns with parent title & sibling rows.
        let expectedCardColor = SettingsStyle.cardBackground(for: resultCell.configurationState).backgroundColor
        #expect(
            resultCell.backgroundConfiguration?.backgroundColor == expectedCardColor,
            "Result markdown detail row should paint card background, got \(String(describing: resultCell.backgroundConfiguration?.backgroundColor))"
        )
        let parentTitleX = parentTitle.convert(parentTitle.bounds, to: screen.collectionView).minX
        let resultMarkdownFrame = resultMarkdownView.convert(resultMarkdownView.bounds, to: screen.collectionView)
        let resultCellFrame = resultCell.convert(resultCell.bounds, to: screen.collectionView)
        #expect(
            abs(resultMarkdownFrame.minX - parentTitleX) < 1.5,
            "Result leading \(resultMarkdownFrame.minX) should align with parent title \(parentTitleX)"
        )
        #expect(
            resultCellFrame.maxX - resultMarkdownFrame.maxX >= 12,
            "Result trailing edge \(resultMarkdownFrame.maxX) runs to card edge \(resultCellFrame.maxX)"
        )
        let modelLabel = try #require(
            timelineAllViews(in: modelCell).compactMap { $0 as? UILabel }.first { $0.text == "Model" }
        )
        let modelLabelX = modelLabel.convert(modelLabel.bounds, to: screen.collectionView).minX
        #expect(
            abs(resultMarkdownFrame.minX - modelLabelX) < 1.5,
            "Result leading \(resultMarkdownFrame.minX) should align with Model \(modelLabelX)"
        )

        let separatorX = resultCell.separatorLayoutGuide.layoutFrame.minX
        let resultLeadingInCell = resultMarkdownView.convert(resultMarkdownView.bounds, to: resultCell).minX
        #expect(
            abs(separatorX - resultLeadingInCell) <= 0.5,
            "Detail separator starts at \(separatorX), document at \(resultLeadingInCell)"
        )

        // 3. Hanging indent on wrapped bullet lines: the wrapped line starts under the item text.
        let layoutManager = try #require(resultTextView.layoutManager)
        layoutManager.ensureLayout(for: resultTextView.textContainer)
        let text = resultTextView.attributedText.string as NSString
        let bulletRange = text.range(of: "adapters.test.ts")
        #expect(bulletRange.location != NSNotFound)
        let firstGlyph = layoutManager.glyphIndexForCharacter(at: bulletRange.location)
        var firstLineGlyphs = NSRange()
        _ = layoutManager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: &firstLineGlyphs)
        let wrappedGlyph = NSMaxRange(firstLineGlyphs)
        #expect(wrappedGlyph < layoutManager.numberOfGlyphs, "expected the bullet text to wrap")
        let paragraphEnd = NSMaxRange(text.lineRange(for: bulletRange))
        #expect(
            layoutManager.characterIndexForGlyph(at: wrappedGlyph) < paragraphEnd,
            "wrapped line should stay in the same bullet item"
        )
        func glyphX(_ glyph: Int) -> CGFloat {
            layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX
                + layoutManager.location(forGlyphAt: glyph).x
        }
        let itemTextX = glyphX(firstGlyph)
        let wrappedLineX = glyphX(wrappedGlyph)
        #expect(
            abs(itemTextX - wrappedLineX) <= 0.5,
            "wrapped bullet line starts at \(wrappedLineX), item text at \(itemTextX)"
        )

        // 4. Resume code block wraps long command lines inside its block without mid-character clipping.
        let resumeIndex = try #require(screen.indexPath(for: "pane-2.resume"))
        screen.collectionView.scrollToItem(at: resumeIndex, at: .centeredVertically, animated: false)
        await settle(screen)
        let resumeCell = try #require(
            screen.collectionView.visibleCells.compactMap { $0 as? PluginScreenMarkdownCell }.first { cell in
                timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == resumeID }
            },
            "expected visible Resume markdown cell"
        )
        let codeBlock = try #require(
            timelineAllViews(in: resumeCell).compactMap { $0 as? NativeCodeBlockView }.first
        )
        let diagnostics = codeBlock.layoutDiagnosticsForTesting()
        #expect(diagnostics.wrapsLines, "Resume code block in plugin markdown row should wrap long commands")
        let codeTextView = try #require(
            timelineAllViews(in: codeBlock).compactMap { $0 as? UITextView }.first {
                $0.accessibilityIdentifier == "markdown.codeBlock.text"
            }
        )
        let codeTextHeight = ceil(
            codeTextView.sizeThatFits(CGSize(width: codeTextView.bounds.width, height: .greatestFiniteMagnitude)).height
        )
        #expect(
            codeTextView.bounds.height >= codeTextHeight - 1,
            "Wrapped code block clipped: height \(codeTextView.bounds.height) < needed \(codeTextHeight)"
        )
        #expect(
            codeTextView.bounds.height > AppFont.monoMedium.lineHeight * 1.5,
            "Long Resume command should wrap onto multiple lines, height \(codeTextView.bounds.height)"
        )
    }

    @Test("standalone brief clears rounded corner clip and mixed-section markdown rows sit on their card")
    func detailsPageBriefAndMixedSectionLayout() async throws {
        let (screen, window) = try showScreen(page: "pane/pane-2")
        defer { hideTestWindow(window) }

        screen.receive(.value(watch: "w", value: detailsPageJSON()))
        await settle(screen) { !screen.items(in: "brief").isEmpty }

        let briefID = "screen.sample.drawer.pane/pane-2.brief.brief.body"
        let briefCell = try #require(
            screen.collectionView.visibleCells.compactMap { $0 as? PluginScreenMarkdownCell }.first { cell in
                timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == briefID }
            }
        )
        let briefMarkdown = try #require(
            timelineAllViews(in: briefCell).compactMap { $0 as? AssistantMarkdownContentView }.first {
                $0.accessibilityIdentifier == briefID
            }
        )
        // Standalone markdown-only section stays off-card (clear background), and its bottom-left
        // glyph must not be clipped by an insetGrouped section corner mask.
        #expect(briefCell.backgroundConfiguration?.backgroundColor == nil || briefCell.backgroundConfiguration?.backgroundColor == .clear)
        let briefFrameInCell = briefMarkdown.convert(briefMarkdown.bounds, to: briefCell)
        let bottomClearance = briefCell.bounds.maxY - briefFrameInCell.maxY
        #expect(
            briefFrameInCell.minX >= 12,
            "Brief left edge sits at \(briefFrameInCell.minX) (clipsToBounds=\(briefCell.clipsToBounds), cornerRadius=\(briefCell.layer.cornerRadius))"
        )
        #expect(
            bottomClearance >= 3.5,
            "Brief last line clears the cell bottom by only \(bottomClearance)"
        )
        #expect(briefFrameInCell.maxX <= briefCell.bounds.maxX)

        // Mixed section ("turn-1") markdown row sits on the card with hanging bullet indents.
        let answerID = "screen.sample.drawer.pane/pane-2.turn-1.turn-1.answer"
        let answerCell = try #require(
            screen.collectionView.visibleCells.compactMap { $0 as? PluginScreenMarkdownCell }.first { cell in
                timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == answerID }
            },
            "expected visible mixed-section answer cell"
        )
        let expectedCardColor = SettingsStyle.cardBackground(for: answerCell.configurationState).backgroundColor
        #expect(answerCell.backgroundConfiguration?.backgroundColor == expectedCardColor)
    }
}
