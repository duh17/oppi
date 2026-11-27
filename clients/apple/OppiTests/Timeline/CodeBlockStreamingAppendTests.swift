import Foundation
import Testing
import UIKit
@testable import Oppi

/// An open fence streams by appending what its code gained to the label, and
/// measuring only the lines from the last one on (`NativeCodeBlockView`). A
/// block that streamed its code must show exactly what a block built once from
/// the same code shows: the same text and attributes, the same label and
/// fitted size, and once closed the same highlighting.
@Suite("Code block streaming append")
@MainActor
struct CodeBlockStreamingAppendTests {
    private static let width: CGFloat = 350
    private static let themeID = ThemeID.dark

    @Test func highlighterFenceMatchesAFreshBuildAtEveryTickAndOnceClosed() throws {
        let streamed = NativeCodeBlockView()
        for code in Self.ticks(of: Self.swiftCode) {
            Self.apply(code, language: "swift", isOpen: true, to: streamed)
            try Self.expectMatchesFreshBuild(streamed, code: code, language: "swift", isOpen: true)
        }

        // The closing fence: the block highlights, now in one pass.
        Self.apply(Self.swiftCode, language: "swift", isOpen: false, highlightScheduling: .synchronous, to: streamed)
        let closed = try Self.expectMatchesFreshBuild(
            streamed, code: Self.swiftCode, language: "swift", isOpen: false, highlightScheduling: .synchronous
        )
        #expect(Self.foregroundColorCount(closed) >= 3, "the closed block is highlighted")
    }

    @Test func growingFenceEditsItsTextOnlyFromTheLastLine() throws {
        let view = NativeCodeBlockView()
        let ticks = Self.ticks(of: Self.swiftCode)
        Self.apply(ticks[0], language: "swift", isOpen: true, to: view)
        let label = try #require(timelineAllTextViews(in: view).first {
            $0.accessibilityIdentifier == "markdown.codeBlock.text"
        })
        let edits = EditLog()
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: label.textStorage,
            queue: nil
        ) { note in
            if let storage = note.object as? NSTextStorage { edits.ranges.append(storage.editedRange) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        for (previous, code) in zip(ticks, ticks.dropFirst()) {
            edits.ranges.removeAll()
            Self.apply(code, language: "swift", isOpen: true, to: view)
            let newline = (previous as NSString).range(of: "\n", options: .backwards)
            let lastLineStart = newline.location == NSNotFound ? 0 : NSMaxRange(newline)
            let expected = NSRange(location: lastLineStart, length: (code as NSString).length - lastLineStart)
            #expect(edits.ranges == [expected], "after \(code.utf8.count) bytes")
        }
    }

    @Test func trailingSpacesMeasureAsInAFreshBuild() throws {
        // A line's trailing spaces take width on a text of one line, and none after a newline.
        let streamed = NativeCodeBlockView()
        for code in ["let x =", "let x = ", "let x = 1 ", "let x = 1 \n", "let x = 1 \n  ", "let x = 1 \n  y  ", "let x = 1 \n  y  \nzz "] {
            Self.apply(code, language: "swift", isOpen: true, to: streamed)
            try Self.expectMatchesFreshBuild(streamed, code: code, language: "swift", isOpen: true)
        }
    }

    @Test func diffLinesTakeTheirColorsAsTheyGrow() throws {
        // One byte a tick: `+` and `++` are added lines, `+++ b/…` a header.
        let streamed = NativeCodeBlockView()
        for end in Self.diffCode.indices.dropFirst() {
            let code = String(Self.diffCode[..<end])
            Self.apply(code, language: "diff", isOpen: true, to: streamed)
            try Self.expectMatchesFreshBuild(streamed, code: code, language: "diff", isOpen: true)
        }
        Self.apply(Self.diffCode, language: "diff", isOpen: true, to: streamed)
        let shown = try Self.expectMatchesFreshBuild(streamed, code: Self.diffCode, language: "diff", isOpen: true)
        #expect(Self.foregroundColorCount(shown) == 3, "text, added and removed lines")
    }

    @Test func changedPrefixOrLanguageBuildsTheWholeTextAndStreamingGoesOn() throws {
        let streamed = NativeCodeBlockView()
        var steps = Self.ticks(of: Self.swiftCode).prefix(12).map { ($0, "swift") }
        let edited = Self.swiftCode.replacingOccurrences(of: "import Foundation", with: "import UIKit")
        steps += Self.ticks(of: edited).dropFirst(14).prefix(10).map { ($0, "swift") }
        steps.append((steps[steps.count - 1].0, "swift"))
        steps += Self.ticks(of: edited).dropFirst(24).map { ($0, "kotlin") }

        for (code, language) in steps {
            Self.apply(code, language: language, isOpen: true, to: streamed)
            try Self.expectMatchesFreshBuild(streamed, code: code, language: language, isOpen: true)
        }
    }

    @Test func wrappedFenceStreamsTheSameAndUnwrapsToTheSameWidth() throws {
        let streamed = NativeCodeBlockView()
        let ticks = Self.ticks(of: Self.swiftCode)
        Self.apply(ticks[0], language: "swift", isOpen: true, to: streamed)
        try Self.tapWrap(streamed)
        for code in ticks.dropFirst() {
            Self.apply(code, language: "swift", isOpen: true, to: streamed)
            try Self.expectMatchesFreshBuild(streamed, code: code, language: "swift", isOpen: true, wrapTaps: 1)
        }
        try Self.tapWrap(streamed)
        try Self.expectMatchesFreshBuild(streamed, code: Self.swiftCode, language: "swift", isOpen: true, wrapTaps: 2)
    }

    // MARK: - Helpers

    /// The ranges a text storage reported edited, in order.
    private final class EditLog: @unchecked Sendable {
        var ranges: [NSRange] = []
    }

    private struct Shown {
        let text: NSAttributedString
        let label: CGSize
        let fitted: CGSize
    }

    private static func apply(
        _ code: String,
        language: String,
        isOpen: Bool,
        highlightScheduling: NativeCodeBlockView.HighlightScheduling = .none,
        to view: NativeCodeBlockView
    ) {
        view.apply(
            language: language,
            code: code,
            palette: themeID.palette,
            isOpen: isOpen,
            themeID: themeID,
            highlightScheduling: highlightScheduling
        )
    }

    /// Compares `streamed` with a block built once from `code`, wrapped as often.
    @discardableResult
    private static func expectMatchesFreshBuild(
        _ streamed: NativeCodeBlockView,
        code: String,
        language: String,
        isOpen: Bool,
        highlightScheduling: NativeCodeBlockView.HighlightScheduling = .none,
        wrapTaps: Int = 0,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> NSAttributedString {
        let fresh = NativeCodeBlockView()
        apply(code, language: language, isOpen: isOpen, highlightScheduling: highlightScheduling, to: fresh)
        for _ in 0 ..< wrapTaps { try tapWrap(fresh) }
        let streamedShown = try shown(streamed)
        let freshShown = try shown(fresh)
        let tick = "after \(code.utf8.count) bytes of \(language)"
        #expect(
            streamedShown.text.isEqual(to: freshShown.text),
            "text or attributes differ \(tick)",
            sourceLocation: sourceLocation
        )
        #expect(streamedShown.label == freshShown.label, "label size differs \(tick)", sourceLocation: sourceLocation)
        #expect(streamedShown.fitted == freshShown.fitted, "fitted size differs \(tick)", sourceLocation: sourceLocation)
        return streamedShown.text
    }

    private static func shown(_ view: NativeCodeBlockView) throws -> Shown {
        let fitted = fittedTimelineSize(for: view, width: width)
        let label = try #require(timelineAllTextViews(in: view).first {
            $0.accessibilityIdentifier == "markdown.codeBlock.text"
        })
        return Shown(text: label.attributedText, label: label.frame.size, fitted: fitted)
    }

    private static func tapWrap(_ view: NativeCodeBlockView) throws {
        let wrap = try #require(timelineAllViews(in: view).compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier == "markdown.codeBlock.wrap"
        })
        wrap.sendActions(for: .touchUpInside)
    }

    /// Prefixes of `code` that grow by 1 to 9 Unicode scalars, as a stream cuts
    /// them: inside lines, at line ends, and inside a character (between a flag's
    /// two halves, before a combining accent).
    private static func ticks(of code: String) -> [String] {
        let scalars = code.unicodeScalars
        var ticks: [String] = []
        var end = scalars.startIndex
        var step = 0
        while end < scalars.endIndex {
            step = step % 9 + 1
            end = scalars.index(end, offsetBy: step, limitedBy: scalars.endIndex) ?? scalars.endIndex
            ticks.append(String(scalars[..<end]))
        }
        return ticks
    }

    private static func foregroundColorCount(_ text: NSAttributedString) -> Int {
        var colors: [UIColor] = []
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let color = value as? UIColor, !colors.contains(color) { colors.append(color) }
        }
        return colors.count
    }

    private static let swiftCode = """
    import Foundation

    /// Streams a fence: 日本語のコメント 🚀, a flag 🇯🇵 and a cafe\u{301}.
    struct Fence: Equatable {
        let lines: [String]
        var isOpen = true

    \tfunc widest(in font: UIFont) -> CGFloat {
            lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        }
    }


    let short = 1
    let aMuchLongerLineThatSetsTheWidthOfTheWholeBlock = Fence(lines: ["a", "b"], isOpen: false)
    let after = "a shorter line after the widest one"
    """

    private static let diffCode = """
    diff --git a/Fence.swift b/Fence.swift
    --- a/Fence.swift
    +++ b/Fence.swift
    @@ -1,4 +1,5 @@
     import Foundation
    -let old = 1
    +let new = 2
    ---not a removed line
     unchanged
    """
}
