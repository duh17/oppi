import Testing
import UIKit
@testable import Oppi

/// A file too large to format opens as plain text, says so, and formats on
/// request. Formatting a 10 MB Markdown file took 6 s and 125 MB; plain text
/// paints 100 MB in a quarter second.
@MainActor
@Suite("Large file reader")
struct LargeFileReaderTests {
    private static func text(bytes: Int) -> String {
        String(repeating: "a", count: bytes)
    }

    @Test func formatsUpToItsLimitAndOpensPlainOneByteOver() {
        let markdownLimit = FullScreenCodeContent.formattedTextByteLimit
        let codeLimit = FullScreenCodeContent.highlightedCodeByteLimit
        let tableLimit = FullScreenCodeContent.tableTextByteLimit
        let cases: [(FullScreenCodeContent, Bool, String)] = [
            (.fromText(Self.text(bytes: markdownLimit), filePath: "notes.md"), false, "Markdown at the limit"),
            (.fromText(Self.text(bytes: markdownLimit + 1), filePath: "notes.md"), true, "Markdown over it"),
            (.fromText(Self.text(bytes: markdownLimit + 1), filePath: "plan.org"), true, "Org over it"),
            (.fromText(Self.text(bytes: codeLimit), filePath: "events.jsonl"), false, "code at its own limit"),
            (.fromText(Self.text(bytes: codeLimit + 1), filePath: "events.jsonl"), true, "code over it"),
            (.fromText("a,b\n" + Self.text(bytes: markdownLimit + 1), filePath: "large.csv"), false, "CSV over 1 MB still opens as a table"),
            (.fromText("a\tb\n" + Self.text(bytes: markdownLimit + 1), filePath: "large.tsv"), false, "TSV over 1 MB still opens as a table"),
            (.fromText(Self.text(bytes: tableLimit + 1), filePath: "huge.csv"), true, "CSV over table limit opens plain"),
            (.fromText(Self.text(bytes: codeLimit + 1), filePath: "server.log"), false, "plain text is never limited"),
        ]
        for (content, opensPlain, label) in cases {
            #expect(content.opensPlain == opensPlain, "\(label)")
        }
    }

    @Test func largeMarkdownOpensPlainWithANoteThatFormatsIt() async throws {
        let text = "# Notes\n\n" + Self.text(bytes: FullScreenCodeContent.formattedTextByteLimit)
        let controller = FullScreenCodeViewController(
            content: .fromText(text, filePath: "notes.md"),
            presentationMode: .embedded(onDismiss: {})
        )
        let window = makeSceneWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        let opened = await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return Self.find(NativeFullScreenSourceBody.self, in: window) != nil
        }
        #expect(opened, "a large Markdown file opens as plain text")
        #expect(Self.find(NativeFullScreenMarkdownBody.self, in: window) == nil)
        let format = try #require(
            Self.find(UIButton.self, in: window) { $0.accessibilityIdentifier == "reader.largeFileNote.format" },
            "the note offers to format the file"
        )
        #expect(format.configuration?.title == "Format Anyway")

        format.sendActions(for: .primaryActionTriggered)
        let formatted = await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return Self.find(NativeFullScreenMarkdownBody.self, in: window) != nil
        }
        #expect(formatted, "Format Anyway renders the Markdown")
        #expect(Self.find(LargeFileNoteView.self, in: window) == nil, "the note goes with the plain text")
    }

    /// A source file over 128 KB is indexed off the main thread, so a body drawn anew has no height at first.
    @Test func aLargeSourceFileKeepsItsPlaceThroughAThemeChangeAndANewVersion() async throws {
        func source(_ version: Int, lines: Int = 8_000) -> String {
            (1...lines).map { "let value\($0) = \($0) // version \(version)" }.joined(separator: "\n")
        }
        let controller = FullScreenCodeViewController(
            content: .fromText(source(1), filePath: "Values.swift"), presentationMode: .embedded(onDismiss: {})
        )
        let window = makeSceneWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func list() -> UICollectionView? {
            controller.installedBodyView.flatMap { Self.find(UICollectionView.self, in: $0) }
        }
        func hasText() -> Bool { list().map { $0.contentSize.height > 20_000 } ?? false }
        try #require(await waitForMainActorCondition(timeout: .seconds(10), hasText))
        list()?.setContentOffset(CGPoint(x: 0, y: 9_000), animated: false)

        var body = controller.installedBodyView
        controller.applyThemeIfNeeded(controller.bodyThemeID == .light ? .dark : .light)
        #expect(controller.installedBodyView !== body)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { hasText() && list()?.contentOffset.y == 9_000 },
                "after a theme change it stands at \(list()?.contentOffset.y ?? -1)")

        list()?.setContentOffset(CGPoint(x: 0, y: 9_000), animated: false)
        body = controller.installedBodyView
        controller.update(content: .fromText(source(2), filePath: "Values.swift"), from: source(1), to: source(2))
        #expect(controller.installedBodyView !== body)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { hasText() && list()?.contentOffset.y == 9_000 },
                "after a new version it stands at \(list()?.contentOffset.y ?? -1)")

        // The next one comes before the last has its place back.
        controller.update(content: .fromText(source(3), filePath: "Values.swift"), from: source(2), to: source(3))
        controller.update(content: .fromText(source(4), filePath: "Values.swift"), from: source(3), to: source(4))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { hasText() && list()?.contentOffset.y == 9_000 },
                "after two versions at once it stands at \(list()?.contentOffset.y ?? -1)")
    }

    private static func find<View: UIView>(
        _ type: View.Type,
        in root: UIView,
        where predicate: (View) -> Bool = { _ in true }
    ) -> View? {
        if let match = root as? View, predicate(match) { return match }
        for subview in root.subviews {
            if let match = find(type, in: subview, where: predicate) { return match }
        }
        return nil
    }
}
