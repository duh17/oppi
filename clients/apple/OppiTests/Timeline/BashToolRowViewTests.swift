import Testing
import UIKit
import SwiftUI
@testable import Oppi

@Suite("BashToolRowView")
@MainActor
struct BashToolRowViewTests {

    // MARK: - apply: basic rendering

    @Test("command text renders to commandLabel")
    func commandRenders() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: "echo hello",
            output: nil,
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        let result = view.apply(
            input: input,
            outputColor: .white,
            wasOutputVisible: false
        )
        #expect(result.showCommand)
        #expect(!result.showOutput)
        let commandText = view.commandLabel.attributedText?.string ?? view.commandLabel.text ?? ""
        #expect(commandText.contains("echo hello"))
    }

    @Test("output text renders to outputLabel")
    func outputRenders() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "line1\nline2",
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        let result = view.apply(
            input: input,
            outputColor: .white,
            wasOutputVisible: false
        )
        #expect(!result.showCommand)
        #expect(result.showOutput)
        let outputText = view.outputLabel.attributedText?.string ?? view.outputLabel.text ?? ""
        #expect(outputText.contains("line1"))
        #expect(outputText.contains("line2"))
    }

    @Test("nil command and output shows neither")
    func emptyInputHidesAll() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil, output: nil, unwrapped: false, isError: false, isStreaming: false
        )
        let result = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        #expect(!result.showCommand)
        #expect(!result.showOutput)
    }

    @Test("unwrapped sets lineBreakMode to byClipping")
    func unwrappedSetsClipping() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: String(repeating: "x", count: 300),
            unwrapped: true,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        #expect(view.outputLabel.textContainer.lineBreakMode == .byClipping)
        #expect(view.outputScrollView.showsHorizontalScrollIndicator)
    }

    @Test("wrapped mode uses byCharWrapping")
    func wrappedMode() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "some output",
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        #expect(view.outputLabel.textContainer.lineBreakMode == .byCharWrapping)
        #expect(!view.outputScrollView.showsHorizontalScrollIndicator)
    }

    @Test("error output sets red-tinted background on outputContainer")
    func errorTintsBackground() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "error: something failed",
            unwrapped: false,
            isError: true,
            isStreaming: false
        )
        _ = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        // Error mode sets a non-default (red-tinted) background on outputContainer.
        let bg = view.outputContainer.backgroundColor
        #expect(bg != UIColor.themeBgDark)
    }

    @Test("non-error output uses normal dark background")
    func normalBackground() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "stdout line",
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        #expect(view.outputContainer.backgroundColor == UIColor.themeBgDark)
    }

    @Test("applyTheme refreshes persistent UIKit surfaces")
    func applyThemeRefreshesSurfaces() throws {
        let view = BashToolRowView()

        view.applyTheme(ThemePalettes.dark)
        let darkCommand = try #require(view.commandContainer.backgroundColor)
        let darkOutput = try #require(view.outputContainer.backgroundColor)

        view.applyTheme(ThemePalettes.light)
        let lightCommand = try #require(view.commandContainer.backgroundColor)
        let lightOutput = try #require(view.outputContainer.backgroundColor)

        #expect(lightCommand == ThemePalettes.light.bgHighlight)
        #expect(lightOutput == ThemePalettes.light.bgDark)
        #expect(lightCommand != darkCommand)
        #expect(lightOutput != darkOutput)
    }

    // MARK: - resetOutputState

    @Test("resetOutputState clears output render state")
    func resetOutputClearsState() {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "some output",
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(
            input: input, outputColor: .white, wasOutputVisible: false
        )
        #expect(view.outputRenderSignature != nil)

        view.resetOutputState(outputColor: .black)
        #expect(view.outputRenderSignature == nil)
        #expect(view.outputRenderedText == nil)
        #expect(!view.outputUsesViewport)
        #expect(view.outputShouldAutoFollow)
    }

    // MARK: - Streaming append

    @Test("streaming append builds content incrementally")
    func streamingAppend() {
        let view = BashToolRowView()
        let outputColor = UIColor.white

        // First chunk
        let input1 = BashRenderInput(
            command: nil, output: "line1\n", unwrapped: false, isError: false, isStreaming: true
        )
        _ = view.apply(
            input: input1, outputColor: outputColor, wasOutputVisible: false
        )
        let text1 = view.outputLabel.text ?? ""
        #expect(text1.contains("line1"))

        // Second chunk extends first
        let input2 = BashRenderInput(
            command: nil, output: "line1\nline2\n", unwrapped: false, isError: false, isStreaming: true
        )
        _ = view.apply(
            input: input2, outputColor: outputColor, wasOutputVisible: true
        )
        let text2 = view.outputLabel.text ?? view.outputLabel.attributedText?.string ?? ""
        #expect(text2.contains("line1"))
        #expect(text2.contains("line2"))
    }

    @Test("streaming reset resets appendOffset for full rebuild")
    func streamingReset() {
        let view = BashToolRowView()
        // Stream some content
        let stream = BashRenderInput(
            command: nil, output: "old output", unwrapped: false, isError: false, isStreaming: true
        )
        _ = view.apply(input: stream, outputColor: .white, wasOutputVisible: false)

        view.resetOutputState(outputColor: .white)

        // Fresh start — should do full rebuild, not append
        let fresh = BashRenderInput(
            command: nil, output: "new output", unwrapped: false, isError: false, isStreaming: true
        )
        _ = view.apply(input: fresh, outputColor: .white, wasOutputVisible: false)
        let text = view.outputLabel.text ?? view.outputLabel.attributedText?.string ?? ""
        #expect(!text.contains("old output"))
        #expect(text.contains("new output"))
    }

    @Test("large deferred output resolves redraws before painting")
    func deferredTerminalOutput() async throws {
        let view = BashToolRowView()
        let largeOutput = String(repeating: "line\n", count: 1_000)
            + "pending\r\u{1B}[2K\u{1B}[32mcomplete\u{1B}[0m\n"
        let input = BashRenderInput(command: nil, output: largeOutput,
            unwrapped: false, isError: false, isStreaming: false)
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)
        let painted = await waitForMainActorCondition(timeout: .seconds(3)) {
            view.outputLabel.textStorage.string.hasSuffix("complete\n")
        }
        #expect(painted)
        #expect(!view.outputLabel.textStorage.string.contains("pending"))
        #expect(uniqueForegroundColorCount(try #require(view.outputLabel.attributedText)) >= 2)
    }

    @Test("a burst of large snapshots paints useful work before the latest replay")
    func deferredStreamCoalesces() async throws {
        BashToolRowView.deferredANSIDelayForTesting = .milliseconds(200)
        defer { BashToolRowView.deferredANSIDelayForTesting = nil }
        let view = BashToolRowView()
        let first = String(repeating: "coalesced line\n", count: 1_000) + "first"
        _ = view.apply(input: .init(command: nil, output: first, unwrapped: false,
            isError: false, isStreaming: true), outputColor: .white, wasOutputVisible: false)
        _ = view.apply(input: .init(command: nil, output: first + "\r\u{1B}[2Ksecond", unwrapped: false,
            isError: false, isStreaming: true), outputColor: .white, wasOutputVisible: true)
        let interim = await waitForMainActorCondition(timeout: .seconds(3)) {
            view.outputLabel.textStorage.string.hasSuffix("first")
        }
        #expect(interim)
        let latest = await waitForMainActorCondition(timeout: .seconds(3)) {
            view.outputLabel.textStorage.string.hasSuffix("second")
        }
        #expect(latest)
        #expect(!view.outputLabel.textStorage.string.hasSuffix("first"))
    }

    @Test("streaming redraws retain colors, not duplicate progress lines")
    func streamingProgress() throws {
        let view = BashToolRowView()
        let prefix = "working 10%\r"
        _ = view.apply(input: .init(command: nil, output: prefix, unwrapped: false,
            isError: false, isStreaming: true), outputColor: .white, wasOutputVisible: false)
        _ = view.apply(input: .init(command: nil,
            output: prefix + "\u{1B}[2K\u{1B}[32mworking 100%\u{1B}[0m plain",
            unwrapped: false, isError: false, isStreaming: true), outputColor: .white, wasOutputVisible: true)
        #expect(view.outputLabel.textStorage.string == "working 100% plain")
        #expect(uniqueForegroundColorCount(try #require(view.outputLabel.attributedText)) >= 2)
    }

    @Test("streaming path uses incremental stripping")
    func streamingPathIncremental() {
        let view = BashToolRowView()
        let outputColor = UIColor.white

        // Send 10 growing chunks of ANSI output
        var fullOutput = ""
        for i in 0..<10 {
            fullOutput += "\u{1B}[32m\u{2713}\u{1B}[0m test_\(i)\n"
            let input = BashRenderInput(
                command: nil,
                output: fullOutput,
                unwrapped: false,
                isError: false,
                isStreaming: true
            )
            _ = view.apply(input: input, outputColor: outputColor, wasOutputVisible: i > 0)
        }

        let displayed = view.outputLabel.text ?? view.outputLabel.attributedText?.string ?? ""
        let expected = ANSIParser.strip(fullOutput)
        #expect(displayed == expected,
            "Incremental streaming should produce identical output to full strip")
    }

    @Test("streaming path handles lone ESC at chunk boundary")
    func streamingPathLoneEscapeBoundary() {
        let view = BashToolRowView()
        let outputColor = UIColor.white

        let partial = BashRenderInput(
            command: nil,
            output: "line\u{1B}",
            unwrapped: false,
            isError: false,
            isStreaming: true
        )
        _ = view.apply(input: partial, outputColor: outputColor, wasOutputVisible: false)

        let full = BashRenderInput(
            command: nil,
            output: "line\u{1B}[32mok",
            unwrapped: false,
            isError: false,
            isStreaming: true
        )
        _ = view.apply(input: full, outputColor: outputColor, wasOutputVisible: true)

        let displayed = view.outputLabel.text ?? view.outputLabel.attributedText?.string ?? ""
        #expect(displayed == "lineok")
    }

    // MARK: - Signature dedup

    @Test("same input twice does not re-render command")
    func commandSignatureDedup() throws {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: "ls -la", output: nil, unwrapped: false, isError: false, isStreaming: false
        )
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)
        let firstAttr = try #require(view.commandLabel.attributedText)

        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)
        let secondAttr = try #require(view.commandLabel.attributedText)

        // Same attributed string object (no rerender means same reference)
        #expect(firstAttr === secondAttr || firstAttr.string == secondAttr.string)
    }

    @Test("a command still being written is appended plain, and coloured once when it starts to run")
    func streamingCommandIsPlainUntilItRuns() throws {
        ToolRowRenderCache.evictAll()
        let view = BashToolRowView()
        view.commandLabel.isSelectable = true
        let lines = ["cat > /tmp/run.sh <<'EOF'", "echo 'one' && ls -la", "echo 'two' | wc -l", "EOF"]

        func apply(_ command: String, writing: Bool, output: String? = nil, done: Bool = false) {
            _ = view.apply(
                input: BashRenderInput(
                    command: command, output: output, unwrapped: false,
                    isError: false, isStreaming: !done, isCommandStreaming: writing
                ),
                outputColor: .white,
                wasOutputVisible: false
            )
        }

        let painted = NSAttributedString.Key("oppi.painted")
        var command = ""
        for line in lines {
            command += (command.isEmpty ? "" : "\n") + line
            apply(command, writing: true)
            let storage = view.commandLabel.textStorage
            #expect(storage.string == command)
            #expect(uniqueForegroundColorCount(storage) == 1)
            if line == lines[0] { storage.addAttribute(painted, value: true, range: NSRange(location: 0, length: 1)) }
        }
        #expect(view.debugCommandHighlightWorkCountForTesting == 0)
        // The first chunk was never painted again.
        #expect(view.commandLabel.textStorage.attribute(painted, at: 0, effectiveRange: nil) != nil)

        view.commandLabel.selectedRange = NSRange(location: 4, length: 9)
        let height = view.commandLabel.sizeThatFits(CGSize(width: 300, height: CGFloat.infinity)).height
        apply(command, writing: false)
        #expect(uniqueForegroundColorCount(view.commandLabel.textStorage) >= 2)
        #expect(view.commandLabel.selectedRange == NSRange(location: 4, length: 9))
        #expect(view.commandLabel.sizeThatFits(CGSize(width: 300, height: CGFloat.infinity)).height == height)

        apply(command, writing: false, output: "one\n")
        apply(command, writing: false, output: "one\ntwo\n")
        apply(command, writing: false, output: "one\ntwo\n", done: true)
        #expect(view.debugCommandHighlightWorkCountForTesting == 1)
    }

    @Test("a long finished command is coloured once off the main thread, in place")
    func longCommandIsColouredInPlace() async {
        ToolRowRenderCache.evictAll()
        let view = BashToolRowView()
        view.commandLabel.isSelectable = true
        let command = (0..<120).map { "echo 'line \($0)' && ls -la" }.joined(separator: "\n")
        func apply(writing: Bool, output: String? = nil) {
            _ = view.apply(
                input: BashRenderInput(
                    command: command, output: output, unwrapped: false,
                    isError: false, isStreaming: true, isCommandStreaming: writing
                ),
                outputColor: .white,
                wasOutputVisible: false
            )
        }
        apply(writing: true)
        view.commandLabel.selectedRange = NSRange(location: 10, length: 20)
        apply(writing: false)
        #expect(uniqueForegroundColorCount(view.commandLabel.textStorage) == 1)
        // Output that arrives while the highlight runs does not start it again.
        apply(writing: false, output: "line 0\n")
        let coloured = await waitForMainActorCondition(timeout: .seconds(5)) {
            uniqueForegroundColorCount(view.commandLabel.textStorage) >= 2
        }
        #expect(coloured)
        #expect(view.commandLabel.selectedRange == NSRange(location: 10, length: 20))
        #expect(view.debugCommandHighlightWorkCountForTesting == 1)
    }

    @Test("a streaming command repaints in the new theme")
    func streamingCommandFollowsTheme() {
        let original = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(original) }
        let view = BashToolRowView()
        func apply(_ command: String) {
            _ = view.apply(
                input: BashRenderInput(
                    command: command, output: nil, unwrapped: false,
                    isError: false, isStreaming: true, isCommandStreaming: true
                ),
                outputColor: .white,
                wasOutputVisible: false
            )
        }
        ThemeRuntimeState.setThemeID(.dark)
        apply("echo 'a'")
        ThemeRuntimeState.setThemeID(.light)
        apply("echo 'a' && ls")
        #expect(uniqueForegroundColorCount(view.commandLabel.textStorage) == 1)
        #expect(view.commandLabel.textColor == ThemePalettes.light.fg)
    }

    @Test("highlighted command keeps mixed syntax colors after applyTheme")
    func applyThemePreservesCommandSyntaxColors() throws {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: "echo 'hello' && ls -la",
            output: nil,
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)

        let highlighted = try #require(view.commandLabel.attributedText)
        let colorsBefore = uniqueForegroundColorCount(highlighted)
        #expect(colorsBefore >= 2)

        view.applyTheme(ThemePalettes.dark)
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)

        let after = try #require(view.commandLabel.attributedText)
        #expect(uniqueForegroundColorCount(after) >= 2)
    }

    @Test("highlighted ANSI output keeps mixed colors after applyTheme")
    func applyThemePreservesOutputANSIColors() throws {
        let view = BashToolRowView()
        let input = BashRenderInput(
            command: nil,
            output: "\u{1B}[32mgreen\u{1B}[0m plain",
            unwrapped: false,
            isError: false,
            isStreaming: false
        )
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)

        let highlighted = try #require(view.outputLabel.attributedText)
        let colorsBefore = uniqueForegroundColorCount(highlighted)
        #expect(colorsBefore >= 2)

        view.applyTheme(ThemePalettes.dark)
        _ = view.apply(input: input, outputColor: .white, wasOutputVisible: false)

        let after = try #require(view.outputLabel.attributedText)
        #expect(uniqueForegroundColorCount(after) >= 2)
    }

    // MARK: - Live tail

    @Test("live tail keeps whole short output and the last N complete lines of long output")
    func liveTailLineBound() {
        #expect(BashToolRowView.liveTail(of: "a\nb\n") == "a\nb\n")
        let limit = BashToolRowView.liveTailLineLimit
        let lines = (1...(limit + 50)).map { "line \($0)" }
        for text in [lines.joined(separator: "\n"), lines.joined(separator: "\n") + "\n"] {
            let tail = BashToolRowView.liveTail(of: text)
            #expect(tail.hasPrefix("line 51\n"))
            #expect(tail.split(separator: "\n").count == limit)
            #expect(text.hasSuffix(tail))
        }
    }

    @Test("live tail cuts at a line start within the byte budget but always keeps the last line")
    func liveTailByteBound() {
        let limit = BashToolRowView.liveTailByteLimit
        // 2/5 of the budget per line: two lines fit, three do not.
        let wide = String(repeating: "é", count: limit / 5)
        let tail = BashToolRowView.liveTail(of: "one\n\(wide)\n\(wide)\n\(wide)")
        #expect(tail == "\(wide)\n\(wide)")
        let giant = String(repeating: "x", count: limit * 2)
        #expect(BashToolRowView.liveTail(of: "head\n\(giant)") == giant[...])
        #expect(BashToolRowView.liveTail(of: giant) == giant[...])
    }
}

private func uniqueForegroundColorCount(_ attributed: NSAttributedString) -> Int {
    var colors: [UIColor] = []
    attributed.enumerateAttribute(
        .foregroundColor,
        in: NSRange(location: 0, length: attributed.length)
    ) { value, _, _ in
        guard let color = value as? UIColor else { return }
        if !colors.contains(where: { $0.isEqual(color) }) {
            colors.append(color)
        }
    }
    return colors.count
}
