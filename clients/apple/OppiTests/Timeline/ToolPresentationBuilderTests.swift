import Testing
import UIKit
import Dispatch

@testable import Oppi

@Suite("ToolPresentationBuilder")
@MainActor
struct ToolPresentationBuilderTests {

    private func emptyContext(
        fileOperation: String? = nil,
        interactive: Bool = false,
        args: [String: JSONValue]? = nil,
        details: JSONValue? = nil,
        expanded: Set<String> = [],
        fullOutput: String = "",
        isLoadingOutput: Bool = false
    ) -> ToolPresentationBuilder.Context {
        var context = ToolPresentationBuilder.Context(
            args: args, details: details, expandedItemIDs: expanded,
            fullOutput: fullOutput, isLoadingOutput: isLoadingOutput,
            callSegments: ToolFileFactsFixture.callSegments(args: args, operation: fileOperation) ?? args?["command"]?.stringValue.map {
                [StyledSegment(text: "$ ", style: .bold), StyledSegment(text: String($0.prefix(200)), style: .accent)]
            }
        )
        if let fileOperation, let (input, output) = ToolFileFactsFixture.facts(fileOperation) {
            context.inputPresentation = input
            context.outputPresentation = output
        }
        // These are producer-authored fixtures, not a client tool-name fallback.
        if args?["command"] != nil {
            context.inputPresentation = .init(fields: ["command": .init(role: "command", language: "shell")])
            context.outputPresentation = .init(kind: "terminal")
        }
        if interactive { context.outputPresentation = .init(kind: "interactive") }
        return context
    }

    @Test("interrupted tool has distinct terminal presentation")
    func interruptedPresentation() {
        let config = ToolPresentationBuilder.build(
            itemID: "t-interrupted", tool: "read",
            argsSummary: "path: README.md",
            outputPreview: "",
            isError: false,
            isDone: true,
            isInterrupted: true,
            context: emptyContext(fileOperation: "read", args: ["path": .string("README.md")])
        )
        let appearance = ToolTimelineRowStatusAppearance.make(
            isDone: true,
            isError: false,
            isInterrupted: true
        )

        #expect(config.isInterrupted)
        #expect(config.trailing == "Interrupted")
        #expect(appearance.symbolName == "exclamationmark.circle.fill")
    }

    // MARK: - Bash

    @Test("bash collapsed shows command text")
    func bashCollapsed() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: ls -la",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("ls -la")])
        )

        #expect(config.title == "ls -la")
        #expect(config.toolNamePrefix == "$")
        #expect(config.preview == nil)
        #expect(!config.isExpanded)
    }

    @Test("bash collapsed hides short output preview")
    func bashCollapsedHidesShortOutputPreview() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: echo hello",
            outputPreview: "hello\nworld",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("echo hello")])
        )

        #expect(config.title == "echo hello")
        #expect(config.preview == nil)
        #expect(!config.isExpanded)
    }

    @Test("bash collapsed hides long output preview")
    func bashCollapsedHidesLongOutputPreview() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: seq 1 10",
            outputPreview: "1\n2\n3\n4",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("seq 1 10")])
        )

        #expect(config.title == "seq 1 10")
        #expect(config.preview == nil)
        #expect(!config.isExpanded)
    }

    @Test("bash expanded shows separated command and output")
    func bashExpanded() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: echo hello",
            outputPreview: "hello",
            isError: false, isDone: true,
            context: emptyContext(
                args: ["command": .string("echo hello")],
                expanded: ["t1"],
                fullOutput: "hello\nworld"
            )
        )

        #expect(config.isExpanded)
        guard case .bash(let command, let output, let unwrapped) = config.expandedContent else {
            Issue.record("Expected .bash content")
            return
        }
        #expect(command == "echo hello")
        #expect(output == "hello\nworld")
        #expect(unwrapped)
        #expect(config.title == "echo hello")
    }

    @Test("terminal expanded keeps server segment title")
    func bashExpandedSuppressesSegmentTitlePreview() {
        var context = emptyContext(args: ["command": .string("npm test")], expanded: ["t1"])
        context.outputPresentation = .init(kind: "terminal")
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: npm test",
            outputPreview: "",
            isError: false, isDone: true,
            context: context
        )

        #expect(config.isExpanded)
        #expect(config.segmentAttributedTitle?.string == "npm test")
        #expect(config.title == "npm test")
        #expect(config.toolNamePrefix == "$")
    }

    @Test("bash with heredoc inline script shows language badge")
    func bashHeredocLanguageBadge() {
        let command = "node - <<'NODE'\nconsole.log('hello');\nNODE"
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: \(command)",
            outputPreview: "hello",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string(command)])
        )

        #expect(config.languageBadge == "JavaScript")
    }

    @Test("bash heredoc badge still detects when marker appears after 200-char title limit")
    func bashHeredocLanguageBadgePastCollapsedLimit() {
        let padding = String(repeating: "x", count: 210)
        let command = "printf '%@' '\(padding)' && python3 - <<'PY'\nprint('hello')\nPY"
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: \(command)",
            outputPreview: "hello",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string(command)])
        )

        #expect(config.segmentAttributedTitle?.string.count == 200)
        #expect(config.languageBadge == "Python")
    }

    @Test("bash with python inline flag shows language badge")
    func bashPythonInlineBadge() {
        let command = "python3 -c 'print(42)'"
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: \(command)",
            outputPreview: "42",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string(command)])
        )

        #expect(config.languageBadge == "Python")
    }

    @Test("bash with plain command has no language badge")
    func bashPlainNoLanguageBadge() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: ls -la",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("ls -la")])
        )

        #expect(config.languageBadge == nil)
    }

    @Test("read zig file shows Zig language badge")
    func readZigLanguageBadge() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: build.zig",
            outputPreview: "const std = @import(\"std\");",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "read", args: ["path": .string("build.zig")])
        )

        #expect(config.languageBadge == "Zig")
    }

    @Test("read markdown file shows Markdown language badge")
    func readMarkdownLanguageBadge() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: README.md",
            outputPreview: "# Hello",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "read", args: ["path": .string("README.md")])
        )

        #expect(config.languageBadge == "Markdown")
    }

    @Test("streaming audio presentation uses compact spoken transcript presentation")
    func streamingAudioPresentationUsesCompactSpokenTranscriptPresentation() {
        let transcript = "This voice text is still streaming but should render like spoken output, not a large generic text viewport."
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "text": .string(transcript),
            "playbackBehavior": .string("playNow"),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "voice-streaming", tool: "example_tts_speak",
            argsSummary: "text: hi",
            outputPreview: transcript,
            isError: false, isDone: false,
            context: emptyContext(
                args: ["text": .string(transcript)],
                details: details,
                expanded: ["voice-streaming"]
            )
        )

        #expect(config.title == "Voice message")
        guard case .audioMessage(let text, let attachmentId, let mimeType, _, let delivery) = config.expandedContent else {
            Issue.record("Expected audio presentation to use .audioMessage compact content")
            return
        }
        #expect(text == transcript)
        #expect(attachmentId.isEmpty)
        #expect(mimeType == "audio/wav")
        #expect(delivery == .playNow)
    }

    @Test("voice-named errors without media metadata render a generic document")
    func voiceSpeakErrorsUseDocumentPresentation() {
        let errorMessage = "voice_speak text has no speakable content after removing URLs/addresses"

        let config = genericDocument(
            itemID: "voice-error", tool: "voice_speak",
            argsSummary: "text: https://example.com/private-link",
            outputPreview: errorMessage,
            isError: true, isDone: true,
            context: emptyContext(
                args: ["text": .string("https://example.com/private-link")],
                expanded: ["voice-error"],
                fullOutput: errorMessage
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected a generic document, not an audio card")
            return
        }
        let blocks = parseCommonMark(text)
        #expect(blocks.contains(.codeBlock(language: "text", code: errorMessage)))
        #expect(blocks.contains { block in
            guard case .table(_, let rows, _) = block else { return false }
            return rows.contains { $0.map { plainText(from: $0) } == ["text", "https://example.com/private-link"] }
        })
        #expect(config.copyOutputText == errorMessage)
    }

    @Test("voice tool uses args transcript when attachment output is placeholder")
    func voiceAttachmentPresentationFallsBackToArgsTranscript() {
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "audio": .object([
                "kind": .string("audio"),
                "id": .string("att-1"),
                "mimeType": .string("audio/wav"),
                "durationSeconds": .number(1.2),
            ]),
        ])
        let transcript = "This transcript should render on first expand from args."

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "voice_speak",
            argsSummary: "text: hi",
            outputPreview: "Voice message",
            isError: false, isDone: true,
            context: emptyContext(args: ["text": .string(transcript)], details: details)
        )

        guard case .audioMessage(let text, let attachmentId, _, _, _) = config.expandedContent else {
            Issue.record("Expected .audioMessage content")
            return
        }
        #expect(text == transcript)
        #expect(attachmentId == "att-1")
    }

    @Test("voice tool uses output transcript when attachment details omit message")
    func voiceAttachmentPresentationFallsBackToOutputTranscript() {
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "audio": .object([
                "kind": .string("audio"),
                "id": .string("att-1"),
                "mimeType": .string("audio/wav"),
                "durationSeconds": .number(1.2),
            ]),
        ])
        let transcript = "This transcript should render on the first expansion."

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "voice_speak",
            argsSummary: "text: hi",
            outputPreview: transcript,
            isError: false, isDone: true,
            context: emptyContext(details: details)
        )

        guard case .audioMessage(let text, let attachmentId, _, _, _) = config.expandedContent else {
            Issue.record("Expected .audioMessage content")
            return
        }
        #expect(text == transcript)
        #expect(attachmentId == "att-1")
    }

    @Test("voice tool uses compact voice message title for attachment expanded content")
    func voiceAttachmentPresentation() {
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "text": .string("You need to restart the server."),
            "audio": .object([
                "kind": .string("audio"),
                "id": .string("att-1"),
                "mimeType": .string("audio/wav"),
                "durationSeconds": .number(1.2),
            ]),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "voice_speak",
            argsSummary: "text: hi",
            outputPreview: "You need to restart the server.",
            isError: false, isDone: true,
            context: emptyContext(details: details)
        )

        #expect(config.title == "Voice message")
        #expect(config.toolNamePrefix == nil)
        #expect(config.glyph == "speaker.wave.2.fill")
        guard case .audioMessage(let text, let attachmentId, let mimeType, let durationSeconds, let delivery) = config.expandedContent else {
            Issue.record("Expected .audioMessage content")
            return
        }
        #expect(text == "You need to restart the server.")
        #expect(attachmentId == "att-1")
        #expect(mimeType == "audio/wav")
        #expect(durationSeconds == 1.2)
        #expect(delivery == nil)
    }

    @Test("generic audio attachment renders even when output text is empty")
    func genericAudioAttachmentRendersWithEmptyOutput() {
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "text": .string("This should still be replayable."),
            "audio": .object([
                "kind": .string("audio"),
                "id": .string("att-generic-1"),
                "mimeType": .string("audio/wav"),
                "durationSeconds": .number(2.4),
            ]),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "generic-voice-1", tool: "example_tts_speak",
            argsSummary: "text: hi",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(details: details)
        )

        #expect(config.title == "Voice message")
        guard case .audioMessage(let text, let attachmentId, let mimeType, let durationSeconds, _) = config.expandedContent else {
            Issue.record("Expected generic audio attachment content")
            return
        }
        #expect(text == "This should still be replayable.")
        #expect(attachmentId == "att-generic-1")
        #expect(mimeType == "audio/wav")
        #expect(durationSeconds == 2.4)
    }

    @Test("audio presentation details map playNow to directSpeak without breaking voice card rendering")
    func audioPresentationPlaybackBehaviorMapsToVoiceDelivery() {
        let details: JSONValue = .object([
            "kind": .string("audio_presentation"),
            "text": .string("Play this now."),
            "playbackBehavior": .string("playNow"),
            "audio": .object([
                "kind": .string("audio"),
                "id": .string("att-audio-1"),
                "mimeType": .string("audio/wav"),
                "durationSeconds": .number(1.0),
            ]),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "generic-audio-1", tool: "example_audio_tool",
            argsSummary: "text: hi",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(details: details)
        )

        guard case .audioMessage(let text, let attachmentId, let mimeType, let durationSeconds, let delivery) = config.expandedContent else {
            Issue.record("Expected generic audio presentation content")
            return
        }
        #expect(text == "Play this now.")
        #expect(attachmentId == "att-audio-1")
        #expect(mimeType == "audio/wav")
        #expect(durationSeconds == 1.0)
        #expect(delivery == .playNow)
    }

    // MARK: - Read

    @Test("read collapsed shows file path")
    func readCollapsed() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: src/server.ts",
            outputPreview: "const x = 1;",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "read", args: ["path": .string("src/server.ts")])
        )

        #expect(config.title == "src/server.ts")
        #expect(config.toolNamePrefix == "file-content")
        #expect(config.segmentAttributedTitle?.string == "src/server.ts")
    }

    @Test("read collapsed skill markdown shows skill label")
    func readCollapsedSkillMarkdown() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: /Users/dev/.pi/agent/skills/oppi-dev/SKILL.md",
            outputPreview: "---\nname: oppi-dev\n---",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "read", args: [
                "path": .string("/Users/dev/.pi/agent/skills/oppi-dev/SKILL.md"),
                "offset": .number(1),
                "limit": .number(220),
            ])
        )

        #expect(config.title == "[skill] oppi-dev:1-220")
        #expect(config.toolNamePrefix == "file-content")
        #expect(config.languageBadge == "Markdown")
        #expect(config.titleLineBreakMode == .byTruncatingMiddle)
    }

    @Test("read expanded skill markdown keeps file path")
    func readExpandedSkillMarkdownKeepsPath() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: /Users/dev/.pi/agent/skills/oppi-dev/SKILL.md",
            outputPreview: "# Oppi Dev",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: [
                    "path": .string("/Users/dev/.pi/agent/skills/oppi-dev/SKILL.md"),
                    "offset": .number(1),
                    "limit": .number(220),
                ],
                expanded: ["t1"],
                fullOutput: "# Oppi Dev"
            )
        )

        #expect(config.title == "[skill] oppi-dev:1-220")
        #expect(config.languageBadge == "Markdown")
        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content")
            return
        }
        #expect(text == "# Oppi Dev")
    }

    @Test("read expanded report markdown keeps workspace file path")
    func readExpandedReportMarkdownKeepsFilePath() {
        let path = ".internal/reports/design-fixes-2026-09-07/motion/REPORT.md"
        let body = "[[.internal/reports/design-fixes-2026-09-07/motion/env-off-beta.png|env-off-beta]]"
        let config = ToolPresentationBuilder.build(
            itemID: "t-report", tool: "read",
            argsSummary: "path: \(path)",
            outputPreview: body,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string(path)],
                expanded: ["t-report"],
                fullOutput: body
            )
        )

        guard case .markdown(let text, let filePath) = config.expandedContent else {
            Issue.record("Expected .markdown content with file path, got \(String(describing: config.expandedContent))")
            return
        }
        #expect(text == body)
        #expect(filePath == path)
    }

    @Test("file facts keep the server-authored title instead of reconstructing it")
    func fileFactsUseServerTitle() {
        var context = ToolPresentationBuilder.Context(
            args: ["path": .string("clients/apple/Oppi/Features/Chat/Support/WorkspaceReviewFileDetailView.swift")],
            expandedItemIDs: [], fullOutput: "", isLoadingOutput: false,
            callSegments: [.init(text: "read ", style: .bold), .init(text: "Producer title", style: .accent)]
        )
        context.inputPresentation = ToolFileFactsFixture.readInput
        context.outputPresentation = .init(kind: "fileContent", provenance: "result")
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read", argsSummary: "misleading path", outputPreview: "",
            isError: false, isDone: true, context: context
        )
        #expect(config.segmentAttributedTitle?.string == "Producer title")
        #expect(config.title == "Producer title")
        #expect(config.toolNamePrefix == "file-content")
    }

    @Test("read expanded shows code with start line")
    func readExpanded() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: server.ts",
            outputPreview: "line content",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("server.ts"), "offset": .number(42)],
                expanded: ["t1"],
                fullOutput: "full content here"
            )
        )

        #expect(config.isExpanded)
        guard case .code(let text, _, let startLine, let filePath) = config.expandedContent else {
            Issue.record("Expected .code content")
            return
        }
        #expect(text == "full content here")
        #expect(startLine == 42)
        #expect(filePath == "server.ts")
    }

    @Test("read loading shows loading message")
    func readLoading() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: server.ts",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("server.ts")],
                expanded: ["t1"],
                isLoadingOutput: true
            )
        )

        guard case .status(let text) = config.expandedContent else {
            Issue.record("Expected .status content for loading state")
            return
        }
        #expect(text == "Loading output…")
    }

    // MARK: - Edit

    @Test("edit collapsed shows diff stats")
    func editCollapsedWithDiff() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "edit",
            argsSummary: "path: file.swift",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "edit", args: [
                "path": .string("file.swift"),
                "edits": .array([
                    .object([
                        "oldText": .string("old line\n"),
                        "newText": .string("new line\nanother line\n"),
                    ]),
                ]),
            ])
        )

        #expect(config.toolNamePrefix == "file-diff")
        #expect(config.trailing == nil, "Args-derived edits show counts without a provenance label")
        #expect(config.editAdded != nil)
        #expect(config.editRemoved != nil)
    }

    @Test("edit expanded shows diff lines")
    func editExpanded() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "edit",
            argsSummary: "path: file.swift",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "edit", args: [
                    "path": .string("file.swift"),
                    "edits": .array([
                        .object([
                            "oldText": .string("old"),
                            "newText": .string("new"),
                        ]),
                    ]),
                ],
                expanded: ["t1"]
            )
        )

        #expect(config.isExpanded)
        guard case .diff(let lines, _) = config.expandedContent else {
            Issue.record("Expected .diff content")
            return
        }
        #expect(!lines.isEmpty)
    }

    @Test("patch-only edit collapsed shows result diff stats")
    func patchOnlyEditCollapsedWithResultDiff() {
        let details: JSONValue = .object([
            "patch": .string("""
            --- a/clients/apple/Oppi/Core/Theme/AppFontConstants.swift
            +++ b/clients/apple/Oppi/Core/Theme/AppFontConstants.swift
            @@ -126,1 +126,3 @@
            -    static let appCaptionMono = Font.system(size: 11, design: .monospaced)
            +    static var appCaptionMono: Font {
            +        Font.system(size: FontPreferences.codePointSize(baseSize: 11), design: .monospaced)
            +    }
            """),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "edit",
            argsSummary: "path: AppFontConstants.swift",
            outputPreview: "Successfully replaced 1 block(s).",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "edit", args: ["path": .string("clients/apple/Oppi/Core/Theme/AppFontConstants.swift")],
                details: details
            )
        )

        #expect(config.editAdded == 3)
        #expect(config.editRemoved == 1)
    }

    @Test("patch-only edit expanded shows result diff lines")
    func patchOnlyEditExpandedWithResultDiff() {
        let details: JSONValue = .object([
            "patch": .string("""
            --- a/clients/apple/Oppi/Core/Theme/AppFontConstants.swift
            +++ b/clients/apple/Oppi/Core/Theme/AppFontConstants.swift
            @@ -126,1 +126,3 @@
            -    static let appCaptionMono = Font.system(size: 11, design: .monospaced)
            +    static var appCaptionMono: Font {
            +        Font.system(size: FontPreferences.codePointSize(baseSize: 11), design: .monospaced)
            +    }
            """),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "edit",
            argsSummary: "path: AppFontConstants.swift",
            outputPreview: "Successfully replaced 1 block(s).",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "edit", args: ["path": .string("clients/apple/Oppi/Core/Theme/AppFontConstants.swift")],
                details: details,
                expanded: ["t1"]
            )
        )

        #expect(config.isExpanded)
        guard case .diff(let lines, _) = config.expandedContent else {
            Issue.record("Expected .diff content")
            return
        }
        #expect(lines.filter { $0.kind == .added }.count == 3)
        #expect(lines.filter { $0.kind == .removed }.count == 1)
    }

    // MARK: - Write

    @Test("only completed successful text writes carry an exact current-file intent")
    func completedWriteCurrentFileIntentEligibility() {
        func build(
            tool: String = "write",
            fileOperation: String? = "write",
            path: JSONValue? = .string("docs/current.md"),
            isError: Bool = false,
            isDone: Bool = true,
            isInterrupted: Bool = false
        ) -> ToolTimelineRowConfiguration {
            var args: [String: JSONValue] = ["content": .string("")]
            args["path"] = path
            return ToolPresentationBuilder.build(
                itemID: "current-file-\(tool)",
                tool: tool,
                argsSummary: "path: fallback.md",
                outputPreview: "",
                isError: isError,
                isDone: isDone,
                isInterrupted: isInterrupted,
                context: emptyContext(fileOperation: fileOperation, args: args, expanded: ["current-file-\(tool)"])
            )
        }

        let emptyWrite = build()
        #expect(emptyWrite.currentFileOpenIntent?.path == "docs/current.md")
        guard case .status(let message) = emptyWrite.expandedContent else {
            Issue.record("An eligible empty write must retain an expanded activation surface")
            return
        }
        #expect(message == "Open current file")
        #expect(build(path: .string("   ")).currentFileOpenIntent == nil)
        #expect(build(path: nil).currentFileOpenIntent == nil)
        #expect(build(isDone: false).currentFileOpenIntent == nil)
        #expect(build(isError: true).currentFileOpenIntent == nil)
        #expect(build(isInterrupted: true).currentFileOpenIntent == nil)
        #expect(build(tool: "read", fileOperation: "read").currentFileOpenIntent == nil)
        #expect(build(tool: "edit", fileOperation: "edit").currentFileOpenIntent == nil)
        #expect(build(tool: "put_file").currentFileOpenIntent?.path == "docs/current.md")
        #expect(build(tool: "extensions.write", fileOperation: nil).currentFileOpenIntent == nil)
        #expect(build(tool: "put_file", fileOperation: nil).currentFileOpenIntent == nil)
        #expect(build(path: .string("image.png")).currentFileOpenIntent == nil)
        #expect(build(path: .string("archive.zip")).currentFileOpenIntent == nil)
    }

    @Test("write collapsed shows file path")
    func writeCollapsed() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: new-file.ts",
            outputPreview: "wrote 42 bytes",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "write", args: ["path": .string("src/new-file.ts")])
        )

        #expect(config.title == "src/new-file.ts")
        #expect(config.toolNamePrefix == "file-mutation")
        #expect(config.trailing == nil)
    }

    @Test("write collapsed shows language badge")
    func writeCollapsedLanguageBadge() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: app.swift",
            outputPreview: "wrote 100 bytes",
            isError: false, isDone: true,
            context: emptyContext(fileOperation: "write", args: [
                "path": .string("src/app.swift"),
                "content": .string("import Foundation"),
            ])
        )

        #expect(config.languageBadge == "Swift")
    }

    @Test("write expanded shows file content with syntax highlighting")
    func writeExpandedCode() {
        let content = "const x = 42;\nconsole.log(x);"
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: index.ts",
            outputPreview: "wrote 30 bytes",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("src/index.ts"),
                    "content": .string(content),
                ],
                expanded: ["t1"],
                fullOutput: "Successfully wrote 30 bytes to src/index.ts"
            )
        )

        guard case .code(let text, let language, let startLine, let filePath) = config.expandedContent else {
            Issue.record("Expected .code content")
            return
        }
        #expect(text == content)
        #expect(language == .typescript)
        #expect(startLine == 1)
        #expect(filePath == "src/index.ts")
        #expect(config.copyOutputText == content)
    }

    @Test("expanded running generic tool shows streamed output instead of waiting placeholder")
    func expandedRunningGenericToolShowsStreamedOutput() {
        let snapshot = """
        Waiting for either

        impl-detached-timeline-follow-20260819
        oppi://session/5c6965d2-591a-4f6c-9676-f7fa400cf370
        status=busy  tools=3

        Last:
        Good, it's busy and already working...
        """

        let empty = ToolPresentationBuilder.build(
            itemID: "t-empty", tool: "oppi",
            argsSummary: "session wait 5c6965d2 --for either",
            outputPreview: "",
            isError: false, isDone: false,
            context: emptyContext(expanded: ["t-empty"])
        )
        guard case .status(let placeholder) = empty.expandedContent else {
            Issue.record("Expected .status placeholder while output is empty")
            return
        }
        #expect(placeholder == "Waiting for output…")

        let streamed = ToolPresentationBuilder.build(
            itemID: "t-wait", tool: "oppi",
            argsSummary: "session wait 5c6965d2 --for either",
            outputPreview: snapshot,
            isError: false, isDone: false,
            context: emptyContext(
                details: .object(["presentationFormat": .string("markdown")]),
                expanded: ["t-wait"],
                fullOutput: snapshot
            )
        )

        guard case .notebook(let cell) = streamed.expandedContent else {
            Issue.record("Expected streamed snapshot in the cell, got \(String(describing: streamed.expandedContent))")
            return
        }
        #expect(cell.running)
        let text = cell.paintedText
        #expect(text.contains("Waiting for either"))
        #expect(text.contains("oppi://session/5c6965d2-591a-4f6c-9676-f7fa400cf370"))
        #expect(text.contains("status=busy  tools=3"))
        #expect(!text.contains("Waiting for output…"))
    }

    @Test("streaming expanded tool without body renders status placeholder")
    func streamingExpandedToolWithoutBodyRendersStatusPlaceholder() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: src/index.ts",
            outputPreview: "",
            isError: false, isDone: false,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("src/index.ts"),
                ],
                expanded: ["t1"]
            )
        )

        #expect(config.isExpanded)
        guard case .status(let message) = config.expandedContent else {
            Issue.record("Expected .status placeholder content")
            return
        }
        #expect(message == "Waiting for output…")
        #expect(config.copyOutputText == nil)
    }

    @Test("write streaming markdown uses incremental markdown pipeline")
    func writeStreamingMarkdown() {
        let content = "# Hello\n\nSome **bold** text."
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: README.md",
            outputPreview: "",
            isError: false, isDone: false,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("README.md"),
                    "content": .string(content),
                ],
                expanded: ["t1"]
            )
        )

        // Streaming markdown files use the incremental markdown pipeline
        // (tail-only CommonMark parse) instead of plain text downgrade.
        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content during streaming, got \(String(describing: config.expandedContent))")
            return
        }
        #expect(text == content)
    }

    @Test("write streaming and done both use markdown for .md files")
    func writeStreamingToDoneMarkdownTransition() {
        let content = "# Hello\n\nSome **bold** text."
        let args: [String: JSONValue] = [
            "path": .string("docs/guide.md"),
            "content": .string(content),
        ]

        // Phase 1: streaming — should be .markdown (incremental pipeline)
        let streaming = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: docs/guide.md",
            outputPreview: "",
            isError: false, isDone: false,
            context: emptyContext(fileOperation: "write", args: args, expanded: ["t1"])
        )
        #expect(modeName(streaming.expandedContent) == "markdown",
                "Streaming write of .md should use markdown mode (incremental pipeline)")

        // Phase 2: done — still .markdown
        let done = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: docs/guide.md",
            outputPreview: "wrote 28 bytes",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: args,
                expanded: ["t1"],
                fullOutput: "Successfully wrote 28 bytes to docs/guide.md"
            )
        )
        #expect(modeName(done.expandedContent) == "markdown",
                "Done write of .md should use markdown mode")
    }

    @Test("write expanded renders markdown files")
    func writeExpandedMarkdown() {
        let content = "# Hello\n\nSome **bold** text."
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: README.md",
            outputPreview: "wrote 28 bytes",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("README.md"),
                    "content": .string(content),
                ],
                expanded: ["t1"],
                fullOutput: "Successfully wrote 28 bytes to README.md"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content")
            return
        }
        #expect(text == content)
    }

    @Test("completed write without requested bytes opens current file, not the result message")
    func writeExpandedFallback() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "write",
            argsSummary: "path: file.txt",
            outputPreview: "wrote 10 bytes",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: ["path": .string("file.txt")],
                expanded: ["t1"],
                fullOutput: "Successfully wrote 10 bytes to file.txt"
            )
        )

        guard case .status(let text) = config.expandedContent else {
            Issue.record("Expected current-file activation surface without invented requested bytes")
            return
        }
        #expect(text == "Open current file")
        #expect(config.currentFileOpenIntent?.path == "file.txt")
        #expect(config.copyOutputText == nil)
    }

    @Test("content-based mode routing stays aligned across read/write/extension")
    func contentBasedModeRoutingParityAcrossToolFamilies() {
        let readMarkdown = ToolPresentationBuilder.build(
            itemID: "read-md", tool: "read",
            argsSummary: "path: README.md",
            outputPreview: "# Header",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("README.md")],
                expanded: ["read-md"],
                fullOutput: "# Header\n\nBody"
            )
        )

        let writeMarkdown = ToolPresentationBuilder.build(
            itemID: "write-md", tool: "write",
            argsSummary: "path: README.md",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("README.md"),
                    "content": .string("# Header\n\nBody"),
                ],
                expanded: ["write-md"],
                fullOutput: "ok"
            )
        )

        let extensionMarkdown = ToolPresentationBuilder.build(
            itemID: "ext-md", tool: "extensions.notes",
            argsSummary: "",
            outputPreview: "# Header\n\nBody",
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["ext-md"],
                fullOutput: "# Header\n\nBody"
            )
        )

        #expect(modeName(readMarkdown.expandedContent) == "markdown")
        #expect(modeName(writeMarkdown.expandedContent) == "markdown")
        #expect(modeName(extensionMarkdown.expandedContent) == "notebook")

        let readCode = ToolPresentationBuilder.build(
            itemID: "read-code", tool: "read",
            argsSummary: "path: App.swift",
            outputPreview: "func app() {}",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("App.swift")],
                expanded: ["read-code"],
                fullOutput: "func app() {}"
            )
        )

        let writeCode = ToolPresentationBuilder.build(
            itemID: "write-code", tool: "write",
            argsSummary: "path: App.swift",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("App.swift"),
                    "content": .string("func app() {}"),
                ],
                expanded: ["write-code"],
                fullOutput: "ok"
            )
        )

        let extensionCode = ToolPresentationBuilder.build(
            itemID: "ext-code", tool: "extensions.codegen",
            argsSummary: "",
            outputPreview: "func app() {}",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "presentationFormat": .string("code"),
                    "language": .string("swift"),
                ]),
                expanded: ["ext-code"],
                fullOutput: "func app() {}"
            )
        )

        #expect(modeName(readCode.expandedContent) == "code")
        #expect(modeName(writeCode.expandedContent) == "code")
        #expect(modeName(extensionCode.expandedContent) == "notebook")

        let editDiff = ToolPresentationBuilder.build(
            itemID: "edit-diff", tool: "edit",
            argsSummary: "path: App.swift",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "edit", args: [
                    "path": .string("App.swift"),
                    "edits": .array([
                        .object([
                            "oldText": .string("let value = 1"),
                            "newText": .string("let value = 2"),
                        ]),
                    ]),
                ],
                expanded: ["edit-diff"]
            )
        )

        let extensionDiff = ToolPresentationBuilder.build(
            itemID: "ext-diff", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("diff")]),
                expanded: ["ext-diff"],
                fullOutput: "--- a/App.swift\n+++ b/App.swift\n@@ -1 +1 @@\n-let value = 1\n+let value = 2"
            )
        )

        #expect(modeName(editDiff.expandedContent) == "diff")
        #expect(modeName(extensionDiff.expandedContent) == "notebook")
    }

    @Test("edit diff uses pi patch absolute line numbers")
    func editDiffUsesPiPatchLineNumbers() throws {
        let config = ToolPresentationBuilder.build(
            itemID: "edit-diff-lines", tool: "edit",
            argsSummary: "path: App.swift",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "edit", args: [
                    "path": .string("App.swift"),
                    "edits": .array([
                        .object([
                            "oldText": .string("var body: some View {\n    HStack(spacing: 5) {\n        if isAnimated {"),
                            "newText": .string("var body: some View {\n    HStack(spacing: 5) {\n        Image(systemName: \"terminal.fill\")\n        if isAnimated {"),
                        ]),
                    ]),
                ],
                details: .object([
                    "patch": .string("""
                    --- App.swift
                    +++ App.swift
                    @@ -314,3 +314,4 @@
                     var body: some View {
                         HStack(spacing: 5) {
                    +        Image(systemName: \"terminal.fill\")
                         if isAnimated {
                    """),
                ]),
                expanded: ["edit-diff-lines"]
            )
        )

        guard case .diff(let lines, _) = config.expandedContent else {
            Issue.record("Expected edit diff content")
            return
        }

        let firstContext = try #require(lines.first { $0.text == "var body: some View {" })
        let added = try #require(lines.first { $0.text.contains("Image(systemName:") })
        #expect(firstContext.oldLineNumber == 314)
        #expect(firstContext.newLineNumber == 314)
        #expect(added.oldLineNumber == nil)
        #expect(added.newLineNumber == 316)
    }

    @Test("read/write CSV and TSV expand as table, not code")
    func delimitedTableToolRowsUseTableViewer() {
        let csv = "date,route\n2026-09-01,Lake"
        let tsv = "split\tpace\nWarmup\t8:40"

        let readCSV = ToolPresentationBuilder.build(
            itemID: "read-csv", tool: "read",
            argsSummary: "path: rides.csv",
            outputPreview: csv,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("rides.csv")],
                expanded: ["read-csv"],
                fullOutput: csv
            )
        )
        let writeCSV = ToolPresentationBuilder.build(
            itemID: "write-csv", tool: "write",
            argsSummary: "path: rides.csv",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("rides.csv"),
                    "content": .string(csv),
                ],
                expanded: ["write-csv"],
                fullOutput: "ok"
            )
        )
        let readTSV = ToolPresentationBuilder.build(
            itemID: "read-tsv", tool: "read",
            argsSummary: "path: splits.tsv",
            outputPreview: tsv,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("splits.tsv")],
                expanded: ["read-tsv"],
                fullOutput: tsv
            )
        )
        let writeTSV = ToolPresentationBuilder.build(
            itemID: "write-tsv", tool: "write",
            argsSummary: "path: splits.tsv",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("splits.tsv"),
                    "content": .string(tsv),
                ],
                expanded: ["write-tsv"],
                fullOutput: "ok"
            )
        )

        #expect(modeName(readCSV.expandedContent) == "delimitedTable")
        #expect(modeName(writeCSV.expandedContent) == "delimitedTable")
        #expect(modeName(readTSV.expandedContent) == "delimitedTable")
        #expect(modeName(writeTSV.expandedContent) == "delimitedTable")

        guard case .document(.delimitedTable(let readTSVText, let readTSVPath)) = readTSV.expandedContent else {
            Issue.record("Expected read TSV table")
            return
        }
        #expect(readTSVText == tsv)
        #expect(readTSVPath == "splits.tsv")

        guard case .document(.delimitedTable(let readText, let readPath)) = readCSV.expandedContent else {
            Issue.record("Expected read CSV table")
            return
        }
        #expect(readText == csv)
        #expect(readPath == "rides.csv")

        guard case .document(.delimitedTable(let writeText, let writePath)) = writeCSV.expandedContent else {
            Issue.record("Expected write CSV table")
            return
        }
        #expect(writeText == csv)
        #expect(writePath == "rides.csv")

        guard case .document(.delimitedTable(let writeTSVText, let writeTSVPath)) = writeTSV.expandedContent else {
            Issue.record("Expected write TSV table")
            return
        }
        #expect(writeTSVText == tsv)
        #expect(writeTSVPath == "splits.tsv")
    }

    @Test("read/write GeoJSON and sniffed JSON FeatureCollection expand as map")
    func geoJSONToolRowsUseMapViewer() {
        let park = """
        {"type":"FeatureCollection","features":[{"type":"Feature","properties":{"name":"Park"},"geometry":{"type":"Point","coordinates":[-122.3,47.6]}}]}
        """
        let places = park

        let readPark = ToolPresentationBuilder.build(
            itemID: "read-park", tool: "read",
            argsSummary: "path: park.geojson",
            outputPreview: park,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("park.geojson")],
                expanded: ["read-park"],
                fullOutput: park
            )
        )
        let writePark = ToolPresentationBuilder.build(
            itemID: "write-park", tool: "write",
            argsSummary: "path: park.geojson",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("park.geojson"),
                    "content": .string(park),
                ],
                expanded: ["write-park"],
                fullOutput: "ok"
            )
        )
        let readPlaces = ToolPresentationBuilder.build(
            itemID: "read-places", tool: "read",
            argsSummary: "path: places.json",
            outputPreview: places,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("places.json")],
                expanded: ["read-places"],
                fullOutput: places
            )
        )
        let writePlaces = ToolPresentationBuilder.build(
            itemID: "write-places", tool: "write",
            argsSummary: "path: places.json",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "write", args: [
                    "path": .string("places.json"),
                    "content": .string(places),
                ],
                expanded: ["write-places"],
                fullOutput: "ok"
            )
        )

        #expect(modeName(readPark.expandedContent) == "geoJSON")
        #expect(modeName(writePark.expandedContent) == "geoJSON")
        #expect(modeName(readPlaces.expandedContent) == "geoJSON")
        #expect(modeName(writePlaces.expandedContent) == "geoJSON")

        guard case .document(.geoJSON(let readParkText, let readParkPath, .geojson)) = readPark.expandedContent else {
            Issue.record("Expected read park.geojson map")
            return
        }
        #expect(readParkText == park)
        #expect(readParkPath == "park.geojson")

        guard case .document(.geoJSON(let writeParkText, let writeParkPath, .geojson)) = writePark.expandedContent else {
            Issue.record("Expected write park.geojson map")
            return
        }
        #expect(writeParkText == park)
        #expect(writeParkPath == "park.geojson")

        guard case .document(.geoJSON(let readPlacesText, let readPlacesPath, .geojson)) = readPlaces.expandedContent else {
            Issue.record("Expected sniffed places.json FeatureCollection map")
            return
        }
        #expect(readPlacesText == places)
        #expect(readPlacesPath == "places.json")

        guard case .document(.geoJSON(let writePlacesText, let writePlacesPath, .geojson)) = writePlaces.expandedContent else {
            Issue.record("Expected write places.json FeatureCollection map")
            return
        }
        #expect(writePlacesText == places)
        #expect(writePlacesPath == "places.json")
    }

    // MARK: - Extension tools

    @Test("extension collapsed uses segments when available")
    func extensionCollapsedWithSegments() throws {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "extensions.backlog",
            argsSummary: "action: create, title: Add tests",
            outputPreview: "",
            isError: false, isDone: true,
            context: .init(
                args: nil, expandedItemIDs: [], fullOutput: "", isLoadingOutput: false,
                callSegments: [
                    StyledSegment(text: "backlog ", style: .bold),
                    StyledSegment(text: "create", style: .muted),
                    StyledSegment(text: " \"Add tests\"", style: .dim),
                ]
            )
        )

        let title = try #require(config.segmentAttributedTitle)
        #expect(title.string == "backlog create \"Add tests\"")
        #expect(config.toolNamePrefix == "backlog")
    }

    @Test("extension collapsed falls back to default when no segments")
    func extensionCollapsedNoSegments() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "extensions.backlog",
            argsSummary: "action: create, title: Add tests",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext()
        )

        // Without segments, falls through to default: tool + argsSummary
        #expect(config.segmentAttributedTitle == nil)
        #expect(config.title.contains("extensions.backlog"))
        #expect(config.toolNamePrefix == "extensions.backlog")
    }

    @Test("extension collapsed path stays within budget versus expanded text path")
    func extensionCollapsedVsExpandedCost() {
        let body = (0..<1_200)
            .map { "line-\($0): append detail" }
            .joined(separator: "\n")
        let args: [String: JSONValue] = [
            "action": .string("append"),
            "id": .string("EXT-a27df231"),
            "body": .string(body),
        ]

        let iterations = 30

        let collapsedStart = DispatchTime.now().uptimeNanoseconds
        for index in 0..<iterations {
            _ = ToolPresentationBuilder.build(
                itemID: "extension-collapsed-\(index)",
                tool: "extensions.backlog",
                argsSummary: "action: append, id: EXT-a27df231",
                outputPreview: "",
                isError: false,
                isDone: true,
                context: emptyContext(args: args)
            )
        }
        let collapsedElapsed = DispatchTime.now().uptimeNanoseconds - collapsedStart

        let expandedStart = DispatchTime.now().uptimeNanoseconds
        for index in 0..<iterations {
            let itemID = "extension-expanded-\(index)"
            _ = ToolPresentationBuilder.build(
                itemID: itemID,
                tool: "extensions.backlog",
                argsSummary: "action: append, id: EXT-a27df231",
                outputPreview: "",
                isError: false,
                isDone: true,
                context: emptyContext(args: args, expanded: [itemID])
            )
        }
        let expandedElapsed = DispatchTime.now().uptimeNanoseconds - expandedStart

        #expect(
            collapsedElapsed <= expandedElapsed + (expandedElapsed / 2),
            "Collapsed build path regressed unexpectedly (collapsed=\(collapsedElapsed), expanded=\(expandedElapsed))"
        )
    }

    @Test("extension markdown collapsed uses segments when available")
    func extensionMarkdownCollapsedWithSegments() throws {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "extensions.notes",
            argsSummary: "text: Some important discovery",
            outputPreview: "",
            isError: false, isDone: true,
            context: .init(
                args: nil, expandedItemIDs: [], fullOutput: "", isLoadingOutput: false,
                callSegments: [
                    StyledSegment(text: "notes ", style: .bold),
                    StyledSegment(text: "\"Some important discovery\"", style: .muted),
                    StyledSegment(text: " [oppi, ios]", style: .dim),
                ],
                resultSegments: [
                    StyledSegment(text: "✓ Saved ", style: .success),
                    StyledSegment(text: "→ journal", style: .muted),
                ]
            )
        )

        let title = try #require(config.segmentAttributedTitle)
        let trailing = try #require(config.segmentAttributedTrailing)
        #expect(title.string == "notes \"Some important discovery\" [oppi, ios]")
        #expect(trailing.string == "✓ Saved → journal")
    }

    @Test("extension markdown expanded auto-detects markdown content")
    func extensionMarkdownExpanded() {
        let markdown = """
        # Discovery

        - item one
        - item two
        """

        let config = genericDocument(
            itemID: "t1", tool: "extensions.notes",
            argsSummary: "",
            outputPreview: markdown,
            isError: false, isDone: true,
            context: emptyContext(
                args: [
                    "text": .string("Full discovery text"),
                    "tags": .array([.string("tag1")]),
                ],
                expanded: ["t1"],
                fullOutput: markdown
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content for extension markdown tool")
            return
        }
        #expect(text.hasSuffix("## Output\n\n" + markdown))
        #expect(text.contains("## Input"))
    }

    @Test("extension streaming uses markdown pipeline (not plain text downgrade)")
    func extensionStreamingUsesMarkdown() {
        let markdown = """
        ## Related

        - server/src/types.ts
        - ios/Oppi/Features/Chat
        """

        let config = genericDocument(
            itemID: "t-streaming-md", tool: "todo",
            argsSummary: "create \"Expand plot extension\"",
            outputPreview: markdown,
            isError: false, isDone: false,
            context: emptyContext(
                expanded: ["t-streaming-md"],
                fullOutput: markdown
            )
        )

        // Streaming extension tools with markdown output use the incremental
        // markdown pipeline instead of downgrading to plain text.
        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content for streaming extension with markdown output, got \(String(describing: config.expandedContent))")
            return
        }
        #expect(text == markdown)
    }

    @Test("extension done renders markdown normally")
    func extensionDoneRendersMarkdown() {
        let markdown = """
        ## Related

        - server/src/types.ts
        - ios/Oppi/Features/Chat
        """

        let config = genericDocument(
            itemID: "t-done-md", tool: "todo",
            argsSummary: "create \"Expand plot extension\"",
            outputPreview: markdown,
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["t-done-md"],
                fullOutput: markdown
            )
        )

        // When done, the same content should render as markdown.
        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected .markdown content for done extension with markdown output")
            return
        }
        #expect(text == markdown)
    }

    @Test("extension expanded honors code presentation hints")
    func extensionExpandedCodeHint() {
        let code = "func extensionMode() -> String {\n    \"ok\"\n}"
        let config = genericDocument(
            itemID: "ext-code", tool: "extensions.codegen",
            argsSummary: "",
            outputPreview: code,
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "presentationFormat": .string("code"),
                    "language": .string("swift"),
                    "filePath": .string("Sources/ExtensionMode.swift"),
                    "expandedText": .string(code),
                    "startLine": .number(42),
                ]),
                expanded: ["ext-code"],
                fullOutput: code
            )
        )

        guard case .markdown(let text, let filePath) = config.expandedContent else {
            Issue.record("Expected Markdown code fence")
            return
        }
        #expect(text == "```swift\n" + code + "\n```")
        #expect(filePath == "Sources/ExtensionMode.swift")
    }

    @Test("extension expanded honors diff presentation hints")
    func extensionExpandedDiffHint() {
        let diffText = """
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,2 +1,2 @@
        -let value = 1
        +let value = 2
        """

        let config = genericDocument(
            itemID: "ext-diff", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: diffText,
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "presentationFormat": .string("diff"),
                    "filePath": .string("Sources/App.swift"),
                ]),
                expanded: ["ext-diff"],
                fullOutput: diffText
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown diff fence")
            return
        }
        #expect(text == "```diff\n" + diffText + "\n```")
    }

    @Test("extension expanded keeps multi-file generic patches as plain text")
    func extensionExpandedMultiFileDiffStaysPlainText() {
        let diffText = """
        --- a/A.swift
        +++ b/A.swift
        @@ -1 +1 @@
        -old-a
        +new-a
        --- a/B.swift
        +++ b/B.swift
        @@ -1 +1 @@
        -old-b
        +new-b
        """

        let hinted = genericDocument(
            itemID: "ext-multi-hint", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: diffText,
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("diff")]),
                expanded: ["ext-multi-hint"],
                fullOutput: diffText
            )
        )
        let auto = genericDocument(
            itemID: "ext-multi-auto", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: diffText,
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["ext-multi-auto"],
                fullOutput: diffText
            )
        )

        guard case .markdown(let hintedText, _) = hinted.expandedContent,
              case .markdown(let autoText, _) = auto.expandedContent else {
            Issue.record("Expected Markdown diff fences")
            return
        }
        #expect(hintedText == "```diff\n" + diffText + "\n```")
        #expect(autoText == hintedText)
        #expect(!hintedText.contains("[render note:"))
        #expect(hintedText.contains("--- a/A.swift"))
        #expect(hintedText.contains("--- a/B.swift"))
    }

    @Test("extension expanded keeps text hunk plus non-hunk second file as plain text")
    func extensionExpandedTextHunkPlusNonHunkSecondFileStaysPlainText() {
        let diffText = """
        --- a/A.swift
        +++ b/A.swift
        @@ -1 +1 @@
        -old-a
        +new-a
        diff --git a/photo.png b/photo.png
        index 1111111..2222222 100644
        Binary files a/photo.png and b/photo.png differ
        """

        let config = genericDocument(
            itemID: "ext-text-binary", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: diffText,
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("diff")]),
                expanded: ["ext-text-binary"],
                fullOutput: diffText
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown diff fence")
            return
        }
        #expect(text == "```diff\n" + diffText + "\n```")
        #expect(!text.contains("[render note:"))
        #expect(text.contains("--- a/A.swift"))
        #expect(text.contains("Binary files a/photo.png and b/photo.png differ"))
    }

    @Test("extension expanded still accepts headerless single-file replacement")
    func extensionExpandedHeaderlessSingleFileDiff() {
        let diffText = """
        -old line
        +new line
        """

        let config = genericDocument(
            itemID: "ext-headerless", tool: "extensions.patch",
            argsSummary: "",
            outputPreview: diffText,
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["ext-headerless"],
                fullOutput: diffText
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown diff fence")
            return
        }
        #expect(text == "```diff\n" + diffText + "\n```")
    }

    @Test("extension expanded mode routing uses visual/json/markdown/text deterministically")
    func extensionExpandedModeRoutingMatrix() {
        let jsonHint = genericDocument(
            itemID: "ext-json-hint", tool: "extensions.lookup",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("json")]),
                expanded: ["ext-json-hint"],
                fullOutput: "{\"b\":2,\"a\":1}"
            )
        )

        guard case .markdown(let hintedJSONText, _) = jsonHint.expandedContent else {
            Issue.record("Expected JSON form")
            return
        }
        #expect(hintedJSONText.contains("| b | 2 |\n| a | 1 |"))

        let autoJSON = genericDocument(
            itemID: "ext-json-auto", tool: "extensions.lookup",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["ext-json-auto"],
                fullOutput: "{\"assigned\":[{\"id\":\"EXT-1\"}],\"open\":[],\"closed\":[]}"
            )
        )

        guard case .markdown(let autoJSONText, _) = autoJSON.expandedContent else {
            Issue.record("Expected JSON form")
            return
        }
        #expect(parseCommonMark(autoJSONText).contains { block in
            guard case .table(_, let rows, _) = block else { return false }
            return rows.contains { $0.map { plainText(from: $0) }.contains("EXT-1") }
        })

        let markdownHint = genericDocument(
            itemID: "ext-md-hint", tool: "extensions.notes",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("markdown")]),
                expanded: ["ext-md-hint"],
                fullOutput: "# Header\n\nBody"
            )
        )

        guard case .markdown(let markdownText, _) = markdownHint.expandedContent else {
            Issue.record("Expected .markdown for explicit markdown format")
            return
        }
        #expect(markdownText == "# Header\n\nBody")

    }

    @Test("extension oversized output uses bounded document previews and complete raw copy")
    func extensionStructuredBudgetHandling() {
        let oversizedJSON = "{\"payload\":\"" + String(repeating: "x", count: 70_000) + "\"}"
        let jsonFallback = genericDocument(
            itemID: "ext-json-over-budget", tool: "extensions.lookup",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("json")]),
                expanded: ["ext-json-over-budget"],
                fullOutput: oversizedJSON
            )
        )

        guard case .markdown(let jsonText, _) = jsonFallback.expandedContent else {
            Issue.record("Expected bounded document for oversized JSON")
            return
        }
        #expect(jsonText.contains("Preview limited to 64 KB"))
        #expect(jsonText.utf8.count < 66000)
        #expect(jsonFallback.copyOutputText == oversizedJSON)

        let oversizedMarkdown = String(repeating: "- row\n", count: 20_000)
        let markdown = genericDocument(
            itemID: "ext-md-over-budget", tool: "extensions.notes",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object(["presentationFormat": .string("markdown")]),
                expanded: ["ext-md-over-budget"],
                fullOutput: oversizedMarkdown
            )
        )

        guard case .markdown(let markdownText, _) = markdown.expandedContent else {
            Issue.record("Expected oversized markdown to stay markdown")
            return
        }
        #expect(!markdownText.contains("markdown preview skipped"))
        #expect(markdownText.contains("Preview limited to 64 KB"))
        #expect(markdown.copyOutputText == oversizedMarkdown)
    }

    @Test("extension expanded preserves invocation-like result bytes without name heuristics")
    func extensionExpandedStripsInvocationEcho() {
        let noisyOutput = """
        remember tags: [6 items], text:
        Oppi timeline epic status sync
        M3 complete, dispatch M4



        Saved to journal: 2026-02-28-mac-studio.md
        """

        let config = genericDocument(
            itemID: "t-remember", tool: "remember",
            argsSummary: "tags: [6 items], text: Oppi timeline epic status sync",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(expanded: ["t-remember"], fullOutput: noisyOutput)
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected sanitized Markdown text fence")
            return
        }
        #expect(text.contains("remember tags: [6 items], text:"))
        #expect(text.contains("M3 complete, dispatch M4"))
        #expect(text.contains("Saved to journal: 2026-02-28-mac-studio.md"))
        #expect(config.copyOutputText == noisyOutput)

        let namespacedOutput = """
        extensions.remember(tags: [2], text: first line
        second line)

        Saved to journal: 2026-02-28-mac-studio.md
        """

        let namespaced = genericDocument(
            itemID: "t-remember-ns", tool: "extensions.remember",
            argsSummary: "tags: [2], text: first line",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(expanded: ["t-remember-ns"], fullOutput: namespacedOutput)
        )

        guard case .markdown(let namespacedText, _) = namespaced.expandedContent else {
            Issue.record("Expected sanitized Markdown text fence")
            return
        }
        #expect(namespacedText.contains("extensions.remember(tags: [2], text: first line"))
        #expect(namespacedText.contains("Saved to journal:"))
    }

    @Test("extension expanded quoted invocation + ansi progress lines reproduces empty-space bug")
    func extensionExpandedQuotedInvocationWithANSIProgressArtifacts() {
        let ansiClearLine = "\u{001B}[2K"
        let ansiProgressBlock = Array(repeating: ansiClearLine, count: 120).joined(separator: "\n")
        let noisyOutput = """
        \(ansiProgressBlock)
        remember "Compacted summary and details"
        \(ansiProgressBlock)

        Saved to journal: 2026-02-28-mac-studio.md
        """

        let config = genericDocument(
            itemID: "t-remember-quoted-ansi", tool: "remember",
            argsSummary: "text: Compacted summary and details",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(expanded: ["t-remember-quoted-ansi"], fullOutput: noisyOutput)
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected sanitized Markdown text fence")
            return
        }
        #expect(text.contains("Saved to journal: 2026-02-28-mac-studio.md"))
        #expect(text.contains("remember \"Compacted"))
        #expect(!text.contains("\u{001B}["))
        #expect(config.copyOutputText == noisyOutput)
    }

    @Test("extension lookup collapsed uses segments when available")
    func extensionLookupCollapsedWithSegments() throws {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "extensions.lookup",
            argsSummary: "query: architecture decisions",
            outputPreview: "",
            isError: false, isDone: true,
            context: .init(
                args: nil, expandedItemIDs: [], fullOutput: "", isLoadingOutput: false,
                callSegments: [
                    StyledSegment(text: "lookup ", style: .bold),
                    StyledSegment(text: "\"architecture decisions\"", style: .muted),
                    StyledSegment(text: " scope:journal", style: .dim),
                    StyledSegment(text: " 7d", style: .dim),
                ],
                resultSegments: [
                    StyledSegment(text: "5 match(es)", style: .success),
                    StyledSegment(text: " — top: ", style: .muted),
                    StyledSegment(text: "[0.85] Design doc", style: .dim),
                ]
            )
        )

        let title = try #require(config.segmentAttributedTitle)
        let trailing = try #require(config.segmentAttributedTrailing)
        #expect(title.string == "lookup \"architecture decisions\" scope:journal 7d")
        #expect(trailing.string == "5 match(es) — top: [0.85] Design doc")
    }

    @Test("extension lookup collapsed falls back to default when no segments")
    func extensionLookupCollapsedNoSegments() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "extensions.lookup",
            argsSummary: "query: test",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext()
        )

        // Without segments, falls through to default: tool + argsSummary
        #expect(config.segmentAttributedTitle == nil)
        #expect(config.title.contains("extensions.lookup"))
    }

    // MARK: - Expanded Text Primitive (details.expandedText)

    @Test("extension expanded uses details.expandedText when present")
    func extensionExpandedTextFromDetails() {
        let config = genericDocument(
            itemID: "t-expanded", tool: "remember",
            argsSummary: "text: Important discovery",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string("Important discovery about architecture.\n\nTags: oppi, design"),
                    "presentationFormat": .string("markdown"),
                ]),
                expanded: ["t-expanded"],
                fullOutput: "Saved to journal: 2026-03-04.md"
            )
        )

        guard case .markdown(let md, _) = config.expandedContent else {
            Issue.record("Expected .markdown content from details.expandedText")
            return
        }

        #expect(md.contains("Important discovery about architecture"))
        #expect(md.contains("Tags: oppi, design"))
        #expect(!md.contains("Saved to journal"))
    }

    @Test("extension expandedText takes precedence over the live-only tui snapshot")
    func extensionExpandedTextFromTuiRenderSnapshot() {
        let config = genericDocument(
            itemID: "t-tui-expanded", tool: "todo",
            argsSummary: "action: get",
            outputPreview: "raw todo output",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string("markdown fallback"),
                    "presentationFormat": .string("markdown"),
                    "tuiRender": .object([
                        "version": .number(1),
                        "source": .string("renderResult"),
                        "width": .number(80),
                        "expandedText": .string("TODO-123\nStatus: open\n\nBody from TUI"),
                    ]),
                ]),
                expanded: ["t-tui-expanded"],
                fullOutput: "raw todo output"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown document")
            return
        }
        #expect(text == "markdown fallback")
        #expect(config.copyOutputText == "raw todo output")
    }

    @Test("extension terminal output strips ANSI and preserves layout in a fence")
    func extensionTerminalExpandedText() {
        let formatted = "\u{001B}[1mAgent\u{001B}[0m\n  Name  Reviewer"
        let config = genericDocument(
            itemID: "t-terminal-expanded", tool: "oppi",
            argsSummary: "agent get agent-1",
            outputPreview: "{\"ok\":true}",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string(formatted),
                    "presentationFormat": .string("terminal"),
                    "data": .object(["agent": .object(["name": .string("Reviewer")])]),
                ]),
                expanded: ["t-terminal-expanded"],
                fullOutput: "{\"ok\":true}"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected ANSI-stripped terminal fence")
            return
        }
        #expect(text == "```text\n" + ANSIParser.strip(formatted) + "\n```")
        #expect(config.copyOutputText == "{\"ok\":true}")
    }

    @Test("terminal presentation stays plain text even when output resembles markdown")
    func extensionTerminalFormatSkipsContentHeuristics() {
        let formatted = "\u{001B}[1m$\u{001B}[0m oppi session get sess-1\n\n## Result\n- **Status:** ready\n--- a/file\n+++ b/file"
        let config = genericDocument(
            itemID: "t-terminal-heuristics", tool: "oppi",
            argsSummary: "session get sess-1",
            outputPreview: "{\"ok\":true}",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string(formatted),
                    "presentationFormat": .string("terminal"),
                ]),
                expanded: ["t-terminal-heuristics"],
                fullOutput: "{\"ok\":true}"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected ANSI-stripped terminal fence")
            return
        }
        #expect(text == "```text\n" + ANSIParser.strip(formatted) + "\n```")
    }

    @Test("extension expanded falls back to raw output when no expandedText")
    func extensionExpandedTextFallback() {
        let config = genericDocument(
            itemID: "t-no-expanded", tool: "extensions.custom",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                expanded: ["t-no-expanded"],
                fullOutput: "plain output text"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown text fence")
            return
        }
        #expect(text == "```text\nplain output text\n```")
    }

    @Test("extension expanded with expandedText and code format renders code")
    func extensionExpandedTextCodeFormat() {
        let code = "func hello() { print(\"world\") }"
        let config = genericDocument(
            itemID: "t-code-expanded", tool: "extensions.codegen",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string(code),
                    "presentationFormat": .string("code"),
                    "language": .string("swift"),
                ]),
                expanded: ["t-code-expanded"],
                fullOutput: "Generated 1 file"
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown code fence")
            return
        }
        #expect(text == "```swift\n" + code + "\n```")
    }

    @Test("extension expanded with empty expandedText uses raw output")
    func extensionExpandedTextEmpty() {
        let config = genericDocument(
            itemID: "t-empty-expanded", tool: "extensions.custom",
            argsSummary: "",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                details: .object([
                    "expandedText": .string(""),
                ]),
                expanded: ["t-empty-expanded"],
                fullOutput: "fallback output"
            )
        )

        // Empty expandedText should fall through to raw output
        guard case .markdown(let text, _) = config.expandedContent else {
            Issue.record("Expected Markdown text fence")
            return
        }
        #expect(text == "```text\nfallback output\n```")
    }

    // MARK: - Unknown Tool

    @Test("unknown tool uses raw name")
    func unknownTool() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "custom_tool",
            argsSummary: "some args",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext()
        )

        #expect(config.title == "custom_tool some args")
        #expect(config.toolNamePrefix == "custom_tool")
    }

    @Test("unknown tool expanded shows output")
    func unknownToolExpanded() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "custom_tool",
            argsSummary: "",
            outputPreview: "tool output text",
            isError: false, isDone: true,
            context: emptyContext(expanded: ["t1"], fullOutput: "full tool output")
        )

        guard case .notebook(let cell) = config.expandedContent else {
            Issue.record("Expected generic tool cell")
            return
        }
        #expect(cell.sources.isEmpty)
        #expect(cell.output == .stdout("full tool output"))
    }

    // MARK: - Title Truncation

    @Test("title is truncated at 240 chars")
    func titleTruncation() {
        let longArgs = String(repeating: "x", count: 300)
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "custom",
            argsSummary: longArgs,
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext()
        )

        #expect(config.title.count == 240)
        #expect(config.title.hasSuffix("…"))
    }

    // MARK: - Error State

    @Test("error state is passed through")
    func errorState() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: bad",
            outputPreview: "command not found",
            isError: true, isDone: true,
            context: emptyContext(args: ["command": .string("bad")])
        )

        #expect(config.isError)
        #expect(config.isDone)
    }

    // MARK: - Inline image content

    /// Any tool's image content block reaches the phone as a data URI after
    /// its text. The row paints it as an image under the caption, copies only
    /// the caption, and opens no text reader full of base64.
    @Test("an extension tool's image content paints as media, not text")
    func extensionToolImageContentPaintsAsMedia() throws {
        let output = "Capture from p-1 (1280x1061).\ndata:image/png;base64,iVBORw0KGgo="
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "custom_capture",
            argsSummary: "",
            outputPreview: output,
            isError: false, isDone: true,
            context: emptyContext(expanded: ["t1"], fullOutput: output)
        )

        guard case .readMedia(let mediaOutput, let filePath, _, let attachments, _) = config.expandedContent else {
            Issue.record("Expected readMedia, got \(String(describing: config.expandedContent))")
            return
        }
        #expect(mediaOutput == output)
        #expect(filePath == nil)
        #expect(attachments.isEmpty)
        #expect(config.copyOutputText == "Capture from p-1 (1280x1061).")
        #expect(config.languageBadge == nil)
        #expect(ToolTimelineRowFullScreenSupport.staticFullScreenContent(
            configuration: config, outputCopyText: nil, terminalTrace: nil
        ) == nil)
    }

    @Test("no media warning for bash tool with data URI")
    func noMediaWarningForBash() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: cat img.txt",
            outputPreview: "data:image/png;base64,abc",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("cat img.txt")])
        )

        #expect(config.languageBadge == nil)
    }

    // MARK: - Resolved File Facts

    @Test(arguments: ["Oppi/App.swift", "README.md"])
    func fileFactsChooseNativeRendererAndLanguage(path: String) {
        let config = ToolPresentationBuilder.build(
            itemID: "file", tool: "inspect_blob", argsSummary: "misleading.txt",
            outputPreview: "result", isError: false, isDone: true,
            context: emptyContext(fileOperation: "read", args: ["path": .string(path)], expanded: ["file"])
        )
        #expect(config.toolNamePrefix == "file-content")
        if path == "README.md" {
            guard case .markdown(let text, let filePath) = config.expandedContent else {
                Issue.record("Expected native Markdown from file facts"); return
            }
            #expect(text == "result")
            #expect(filePath == path)
            #expect(config.languageBadge == "Markdown")
        } else {
            guard case .code(let text, let language, _, let filePath) = config.expandedContent else {
                Issue.record("Expected native code from file facts"); return
            }
            #expect(text == "result")
            #expect(filePath == path)
            #expect(language == .swift)
            #expect(config.languageBadge == "Swift")
        }
    }

    // MARK: - Collapsed image read presentation

    @Test("read image file stays header-only when collapsed")
    func readImageCollapsedPreview() {
        let fakeBase64 = "iVBORw0KGgo="
        let output = "Read image file [image/png]\ndata:image/png;base64,\(fakeBase64)"

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: icon.png",
            outputPreview: output,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("icon.png")],
                fullOutput: output
            )
        )

        #expect(config.collapsedImageBase64 == nil)
        #expect(config.collapsedImageMimeType == nil)
        #expect(config.languageBadge == FileKind.image.displayLabel)
    }

    @Test("read non-image file has no collapsed image preview")
    func readTextFileNoImagePreview() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: server.ts",
            outputPreview: "const x = 1;",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("server.ts")],
                fullOutput: "const x = 1;"
            )
        )

        #expect(config.collapsedImageBase64 == nil)
        #expect(config.collapsedImageMimeType == nil)
    }

    @Test("read image with no data URI yet has no preview")
    func readImageNoDataURIYet() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: icon.png",
            outputPreview: "Read image file [image/png]",
            isError: false, isDone: false,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("icon.png")],
                fullOutput: "Read image file [image/png]"
            )
        )

        #expect(config.collapsedImageBase64 == nil)
    }

    @Test("expanded image read uses readMedia content")
    func readImageExpandedUsesReadMedia() {
        let fakeBase64 = "iVBORw0KGgo="
        let output = "Read image file [image/png]\ndata:image/png;base64,\(fakeBase64)"

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: icon.png",
            outputPreview: output,
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("icon.png")],
                expanded: ["t1"],
                fullOutput: output
            )
        )

        #expect(config.isExpanded)
        guard case .readMedia = config.expandedContent else {
            Issue.record("Expected .readMedia content for image read")
            return
        }
        #expect(config.collapsedImageBase64 == nil)
        #expect(config.languageBadge == FileKind.image.displayLabel)
    }

    @Test("expanded image read uses attachment metadata without base64 output")
    func readImageExpandedUsesAttachmentMetadata() {
        let details: JSONValue = .object([
            "media": .array([
                .object([
                    "kind": .string("image"),
                    "id": .string("att-image-1"),
                    "mimeType": .string("image/png"),
                    "fileName": .string("icon.png"),
                    "sizeBytes": .number(1234),
                    "sha256": .string("abc123"),
                    "width": .number(80),
                    "height": .number(220),
                ])
            ])
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: icon.png",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read", args: ["path": .string("icon.png")],
                details: details,
                expanded: ["t1"],
                fullOutput: ""
            )
        )

        guard case .readMedia(let output, let filePath, _, let attachments, let fileKind) = config.expandedContent else {
            Issue.record("Expected .readMedia content for image attachment read")
            return
        }
        #expect(output.isEmpty)
        #expect(filePath == "icon.png")
        #expect(fileKind == .image)
        #expect(attachments.first?.id == "att-image-1")
        #expect(attachments.first?.sizeBytes == 1234)
        #expect(attachments.first?.sha256 == "abc123")
        #expect(attachments.first?.height == 220)
    }

    @Test("expanded image read does not repeat the header path as input")
    func readImageExpandedOmitsRedundantPathInput() {
        let path = "/Users/example/workspace/oppi/.internal/release-notes/artifacts/build-53-whats-new-light-v2.png"
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "read",
            argsSummary: "path: \(path)",
            outputPreview: "Read image file [image/png]",
            isError: false, isDone: true,
            context: emptyContext(
                fileOperation: "read",
                args: ["path": .string(path)],
                expanded: ["t1"],
                fullOutput: "Read image file [image/png]"
            )
        )

        #expect(config.inspectionSupplement == nil)
        #expect(config.title.contains("build-53-whats-new-light-v2.png"))
        #expect(!config.title.hasPrefix("read "))
        guard case .readMedia = config.expandedContent else {
            Issue.record("Expected image read media")
            return
        }
    }

    @Test("generic image tool does not use raw details image for collapsed preview")
    func genericImageHasNoCollapsedPreviewFromDetails() {
        let details: JSONValue = .object([
            "image": .object([
                "kind": .string("image"),
                "id": .string("att-image-1"),
                "mimeType": .string("image/png"),
                "fileName": .string("kitten.png")
            ])
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "imagen",
            argsSummary: "prompt: cat portrait",
            outputPreview: "Generated image",
            isError: false, isDone: true,
            context: emptyContext(details: details, fullOutput: "Generated image")
        )

        #expect(config.collapsedImageBase64 == nil)
        #expect(config.collapsedImageMimeType == nil)
    }

    @Test("generic image tool uses attachment details for expanded media content")
    func genericImageExpandedUsesAttachmentReadMedia() {
        let details: JSONValue = .object([
            "image": .object([
                "kind": .string("image"),
                "id": .string("att-image-1"),
                "mimeType": .string("image/png"),
                "fileName": .string("kitten.png"),
                "width": .number(512),
                "height": .number(384)
            ])
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "imagen",
            argsSummary: "prompt: cat portrait",
            outputPreview: "Generated image",
            isError: false, isDone: true,
            context: emptyContext(details: details, expanded: ["t1"], fullOutput: "Generated image")
        )

        guard case .readMedia(let output, let filePath, _, let attachments, _) = config.expandedContent else {
            Issue.record("Expected .readMedia content for generic image tool")
            return
        }
        #expect(output == "Generated image")
        #expect(filePath == "kitten.png")
        #expect(attachments.first?.id == "att-image-1")
        #expect(attachments.first?.width == 512)
        #expect(config.copyOutputText == "Generated image")
    }

    @Test("ask collapsed row uses question mark icon and question count")
    func askCollapsedUsesQuestionPresentation() {
        let args: [String: JSONValue] = [
            "questions": .array([
                .object([
                    "id": .string("scope"),
                    "question": .string("Which scope should I use?"),
                    "options": .array([
                        .object(["value": .string("small"), "label": .string("Small")])
                    ])
                ]),
                .object([
                    "id": .string("details"),
                    "question": .string("Which details should be preserved?")
                ])
            ]),
            "allowCustom": .bool(true),
        ]

        let config = ToolPresentationBuilder.build(
            itemID: "ask-1", tool: "ask",
            argsSummary: "allowCustom: true, questions: [2 items]",
            outputPreview: "",
            isError: false, isDone: false,
            context: emptyContext(interactive: true, args: args)
        )

        #expect(config.title == "2 questions")
        #expect(config.isInteractive)
        #expect(config.glyph == "questionmark")
    }

    @Test("ask collapsed row ignores server segment question text")
    func askCollapsedIgnoresServerSegmentQuestionText() {
        let args: [String: JSONValue] = [
            "questions": .array([
                .object(["id": .string("scope"), "question": .string("Which scope should I use?")]),
                .object(["id": .string("details"), "question": .string("Which details should be preserved?")])
            ])
        ]

        let config = ToolPresentationBuilder.build(
            itemID: "ask-1", tool: "ask",
            argsSummary: "questions: [2 items]",
            outputPreview: "",
            isError: false, isDone: true,
            context: {
                var context = emptyContext(interactive: true, args: args)
                context = ToolPresentationBuilder.Context(args: args, expandedItemIDs: [], fullOutput: "", isLoadingOutput: false,
                    callSegments: [StyledSegment(text: "ask ", style: .bold), StyledSegment(text: "2 questions · Which scope should I use?", style: .muted)])
                context.outputPresentation = .init(kind: "interactive")
                return context
            }()
        )

        #expect(config.title == "2 questions")
        #expect(config.segmentAttributedTitle == nil)
    }

    @Test("interactive inspection retains Input and Output independently of answer receipt")
    func askExpandedDoesNotDuplicateUserAnswerReceipt() {
        let questions: JSONValue = .array([
            .object([
                "id": .string("scope"),
                "question": .string("Which scope should I use?"),
                "options": .array([
                    .object(["value": .string("small"), "label": .string("Small patch")]),
                    .object(["value": .string("full"), "label": .string("Full refactor")]),
                ])
            ])
        ])
        let details: JSONValue = .object([
            "questions": questions,
            "answers": .object(["scope": .string("full")]),
            "allIgnored": .bool(false),
        ])

        let config = ToolPresentationBuilder.build(
            itemID: "ask-1", tool: "ask",
            argsSummary: "allowCustom: true, questions: [1 items]",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(
                interactive: true,
                args: ["questions": questions],
                details: details,
                expanded: ["ask-1"]
            )
        )

        guard case .markdown(let text, _) = config.expandedContent else { Issue.record("Expected inspection"); return }
        #expect(text.contains("## Input"))
        #expect(text.contains("## Output"))
        #expect(text.contains("Full refactor"))
        #expect(config.copyOutputText == nil)
    }

    @Test("non-read tool has no collapsed image preview")
    func bashNoImagePreview() {
        let config = ToolPresentationBuilder.build(
            itemID: "t1", tool: "bash",
            argsSummary: "command: cat icon.png",
            outputPreview: "",
            isError: false, isDone: true,
            context: emptyContext(args: ["command": .string("cat icon.png")])
        )

        #expect(config.collapsedImageBase64 == nil)
    }
}

/// The generic Input/Calls/Output document behind Mac and iOS Markdown rows.
/// iOS paints generic calls as notebook cells, so document-format tests swap the
/// cell for the descriptor's document and keep every other row fact.
private func genericDocument(
    itemID: String,
    tool: String,
    argsSummary: String,
    outputPreview: String,
    isError: Bool,
    isDone: Bool,
    context: ToolPresentationBuilder.Context
) -> ToolTimelineRowConfiguration {
    var config = ToolPresentationBuilder.build(
        itemID: itemID, tool: tool, argsSummary: argsSummary, outputPreview: outputPreview,
        isError: isError, isDone: isDone, context: context
    )
    guard case .notebook = config.expandedContent else { return config }
    let presentation = ToolContentDescriptorBuilder.build(
        tool: tool, argsSummary: argsSummary, outputPreview: outputPreview, isError: isError, isDone: isDone,
        context: .init(
            args: context.args, details: context.details, fullOutput: context.fullOutput,
            isLoadingOutput: context.isLoadingOutput, inputPresentation: context.inputPresentation,
            nestedCalls: context.nestedCalls, previewOnly: context.previewOnly, totalBytes: context.totalBytes,
            display: context.display, outputPresentation: context.outputPresentation,
            outputAvailability: context.outputAvailability
        )
    )
    if case .markdown(let document) = presentation.content {
        config.expandedContent = .markdown(text: document.text, filePath: document.filePath)
    }
    return config
}

private func modeName(_ content: ToolPresentationBuilder.ToolExpandedContent?) -> String {
    switch content {
    case .bash:
        return "bash"
    case .diff:
        return "diff"
    case .code:
        return "code"
    case .markdown:
        return "markdown"
    case .readMedia:
        return "readMedia"
    case .audioMessage:
        return "audioMessage"
    case .status:
        return "status"
    case .text:
        return "text"
    case .document(let family):
        return family.kindName
    case .notebook:
        return "notebook"
    case nil:
        return "nil"
    }
}
