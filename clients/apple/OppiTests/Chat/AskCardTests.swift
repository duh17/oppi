import Foundation
import Testing
import UIKit

@testable import Oppi

@Suite("AskCard")
@MainActor
struct AskCardTests {
    // MARK: - Test Fixtures

    private static func singleSelectRequest() -> AskRequest {
        AskRequest(
            id: "ask-1",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "approach",
                    question: "What testing approach?",
                    options: [
                        AskOption(value: "unit", label: "Unit tests", description: "Fast, isolated"),
                        AskOption(value: "integration", label: "Integration", description: "End-to-end"),
                        AskOption(value: "both", label: "Both", description: nil),
                    ],
                    multiSelect: false
                ),
            ],
            allowCustom: true,
            timeout: nil
        )
    }

    private static func multiQuestionRequest() -> AskRequest {
        AskRequest(
            id: "ask-2",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "approach",
                    question: "Testing approach?",
                    options: [
                        AskOption(value: "unit", label: "Unit", description: nil),
                        AskOption(value: "integration", label: "Integration", description: nil),
                    ],
                    multiSelect: false
                ),
                AskQuestion(
                    id: "frameworks",
                    question: "Which frameworks?",
                    options: [
                        AskOption(value: "jest", label: "Jest", description: "Mature"),
                        AskOption(value: "vitest", label: "Vitest", description: "Fast"),
                        AskOption(value: "playwright", label: "Playwright", description: "E2E"),
                    ],
                    multiSelect: true
                ),
            ],
            allowCustom: true,
            timeout: 120_000
        )
    }

    private static func multiSelectOnlyRequest() -> AskRequest {
        AskRequest(
            id: "ask-3",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "features",
                    question: "Which features?",
                    options: [
                        AskOption(value: "a", label: "Feature A", description: nil),
                        AskOption(value: "b", label: "Feature B", description: nil),
                    ],
                    multiSelect: true
                ),
            ],
            allowCustom: false,
            timeout: nil
        )
    }

    @Test("Inline question display extracts fenced command preview")
    func inlineQuestionDisplayExtractsFencedCommandPreview() {
        let question = """
        Git push

        Pushing writes to a remote repository.

        ### Command

        ```bash
        git push origin main
        ```
        """

        let display = AskCard.inlineQuestionDisplay(for: question, encoding: .ask)

        #expect(display.summary == "Git push\n\nPushing writes to a remote repository.")
        #expect(display.commandPreview == "git push origin main")
    }

    @Test("Inline question display extracts unfenced command preview")
    func inlineQuestionDisplayExtractsUnfencedCommandPreview() {
        let question = """
        Review this command before allowing it.

        ### Command

        npm test -- --runInBand

        Allow this tool call?
        """

        let display = AskCard.inlineQuestionDisplay(for: question, encoding: .ask)

        #expect(display.summary == "Review this command before allowing it.")
        #expect(display.commandPreview == "npm test -- --runInBand")
    }

    @Test("A Command heading inside a fenced block is content, not the Command section")
    func inlineQuestionDisplayIgnoresCommandHeadingInsideFence() {
        let question = """
        Create agent?

        **Instructions**
        ````text
        Be helpful.
        # Command
        Nothing is created; preview only.
        ````
        **Model** sonnet

        ## Command

        npm test
        """

        let display = AskCard.inlineQuestionDisplay(for: question, encoding: .ask)

        #expect(display.summary.contains("Nothing is created; preview only."))
        #expect(display.summary.contains("**Model** sonnet"))
        #expect(display.commandPreview == "npm test")

        let onlyInFence = AskCard.inlineQuestionDisplay(
            for: "Hi\n\n~~~diff\n+ a\n# Command\n+ b\n~~~\n**Model** x",
            encoding: .ask
        )
        #expect(onlyInFence.commandPreview == nil)
        #expect(onlyInFence.summary.contains("**Model** x"))
    }

    @Test("An extension request is shown whole: its # Command line is its own text")
    func inlineQuestionDisplayKeepsExtensionRequestWhole() throws {
        let request = ExtensionUIRequest(
            id: "ext-command",
            sessionId: "s1",
            method: "select",
            title: "Send a message to “Planning”?",
            options: ["Send Message", "Cancel"],
            message: "Message (22 characters)\n\n# Command\n\nDetails: POST /sessions/x1/command"
        )
        let ask = try #require(request.askRequest)
        #expect(ask.responseEncoding == .extensionSelect)

        let display = AskCard.inlineQuestionDisplay(
            for: try #require(ask.questions.first).question,
            encoding: ask.responseEncoding
        )

        #expect(display.commandPreview == nil)
        #expect(display.summary.contains("# Command"))
        #expect(display.summary.contains("Details: POST /sessions/x1/command"))
    }

    @Test("Inline question display leaves ordinary questions unchanged")
    func inlineQuestionDisplayLeavesOrdinaryQuestionUnchanged() {
        let display = AskCard.inlineQuestionDisplay(for: "Pick an option", encoding: .ask)

        #expect(display.summary == "Pick an option")
        #expect(display.commandPreview == nil)
    }

    @Test("A first plain paragraph leads as the title over a Markdown body")
    func inlineQuestionPartsSplitsTitleFromBody() {
        let parts = AskCard.inlineQuestionParts(for: """
        Change Agent \u{201C}QA reviewer\u{201D}?

        Instructions changed

        **Model** fable-5 \u{2192} sonnet-5-5
        """)

        #expect(parts.title == "Change Agent \u{201C}QA reviewer\u{201D}?")
        #expect(parts.body == "Instructions changed\n\n**Model** fable-5 \u{2192} sonnet-5-5")
    }

    @Test("A lone paragraph is only a title; block syntax up front leaves no title")
    func inlineQuestionPartsEdges() {
        #expect(AskCard.inlineQuestionParts(for: "Pick an option") == .init(title: "Pick an option", body: nil))
        #expect(AskCard.inlineQuestionParts(for: "Line one\nline two") == .init(title: "Line one\nline two", body: nil))
        for opening in ["- first item", "1. first item", "```diff", "> quoted", "## Heading", "| a | b |"] {
            let text = "\(opening)\n\nafter"
            #expect(AskCard.inlineQuestionParts(for: text) == .init(title: nil, body: text), "\(opening)")
        }
    }

    // MARK: - Folded Card Fit

    private static func controlReviewRequest(extraMessage: String = "") -> AskRequest {
        let request = ExtensionUIRequest(
            id: "control-review",
            sessionId: "session-1",
            method: "select",
            title: "Change Agent \u{201C}QA reviewer\u{201D}?",
            options: ["Apply Change", "Cancel"],
            message: """
            Instructions changed \u{00B7} Model fable-5 \u{2192} sonnet-5-5

            **Instructions**
            ```diff
            - Review carefully.
            + QA-APPLIED-YES
            ```
            **Model** fable-5 \u{2192} sonnet-5-5
            \(extraMessage)
            Details: PATCH /agents/KQdEFkKi \u{00B7} version 1
            """
        )
        return testUnwrap(request.askRequest)
    }

    private static func openCard(_ request: AskRequest, width: CGFloat = 370) -> (AskCardView, height: CGFloat) {
        let card = AskCardView()
        card.apply(AskCardViewState(
            request: request,
            page: 0,
            answers: [:],
            isSubmitted: false,
            colors: .placeholder,
            reduceMotion: true
        ))
        let height = card.preferredHeight(for: width)
        card.frame = CGRect(x: 0, y: 0, width: width, height: height)
        card.layoutIfNeeded()
        return (card, height)
    }

    @Test("The card shows a long message whole, above every option")
    func longMessageIsShownWhole() throws {
        let long = (1...40).map { "Field \($0): a value that adds a line to the message" }.joined(separator: "\n\n")
        let (card, height) = Self.openCard(Self.controlReviewRequest(extraMessage: long))
        let (_, short) = Self.openCard(Self.controlReviewRequest())

        #expect(height > short + 600, "the whole message has its height")
        #expect(card.scrollView.contentSize.height <= card.scrollView.bounds.height + 0.5, "nothing is left out")
        let options = Self.views(in: card, identifierPrefix: "ask.option.")
        #expect(options.count == 2)
        let last = try #require(Self.texts(in: card).last { ($0.text ?? "").contains("Field 40") })
        for option in options {
            #expect(option.convert(option.bounds, to: card).minY >= last.convert(last.bounds, to: card).maxY)
        }
    }

    private static func texts(in view: UIView) -> [UITextView] {
        view.subviews.flatMap { subview in (subview as? UITextView).map { [$0] } ?? texts(in: subview) }
    }

    @Test("An extension title with a blank line and Markdown stays the title, verbatim")
    func extensionTitleStaysWholeAndPlain() throws {
        let title = "Change **Agent**?\n\n`QA reviewer` inherits"
        let request = try #require(ExtensionUIRequest(
            id: "titled", sessionId: "session-1", method: "select", title: title,
            options: ["Apply", "Cancel"], message: "**Body** line\n\n- one\n- two"
        ).askRequest)
        let question = try #require(request.questions.first)
        let parts = AskCard.inlineQuestionParts(for: question.question, title: question.title)

        #expect(parts.title == title)
        #expect(parts.titleIsVerbatim)
        #expect(parts.body == "**Body** line\n\n- one\n- two")

        let (card, _) = Self.openCard(request)
        let labels = Self.labels(in: card).map { $0.attributedText?.string ?? $0.text ?? "" }
        #expect(labels.contains(title), "title text must render as plain text, Markdown characters intact")
    }

    @Test("Diff blocks color added and removed lines with the theme's diff colors")
    func diffBlockUsesThemeDiffColors() throws {
        let themeID = ThemeRuntimeState.currentThemeID()
        let palette = themeID.palette
        let markdown = "```diff\n--- a/file\n+++ b/file\n context\n- old line\n+ new line\n```"
        for compact in [false, true] {
            let view = AssistantMarkdownContentView()
            view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
            view.apply(configuration: .make(
                content: markdown,
                isStreaming: false,
                themeID: themeID,
                renderingMode: .export,
                compactCodeBlocks: compact
            ))
            view.layoutIfNeeded()
            let text = try #require(Self.views(in: view, identifierPrefix: "markdown.codeBlock.text").first as? UITextView)
            let attributed = text.attributedText ?? NSAttributedString()
            func color(ofLineStarting prefix: String) throws -> UIColor? {
                let range = try #require((attributed.string as NSString).range(of: prefix).location != NSNotFound
                    ? (attributed.string as NSString).range(of: prefix) : nil)
                return attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
            }
            #expect(try color(ofLineStarting: "- old") == palette.toolDiffRemoved, "compact=\(compact)")
            #expect(try color(ofLineStarting: "+ new") == palette.toolDiffAdded, "compact=\(compact)")
            let header = Self.views(in: view, identifierPrefix: "markdown.codeBlock.language").first
            let headerHidden = header.map { label in
                sequence(first: label, next: { $0.superview }).contains { $0.isHidden }
            }
            #expect(headerHidden == compact, "compact=\(compact) header hidden")
        }
    }

    private static func views(in view: UIView, identifierPrefix: String) -> [UIView] {
        view.subviews.flatMap { subview -> [UIView] in
            let own = (subview.accessibilityIdentifier?.hasPrefix(identifierPrefix) == true) ? [subview] : []
            return own + views(in: subview, identifierPrefix: identifierPrefix)
        }
    }

    // MARK: - Option Row Sizing

    @Test("Long multi-line option titles and descriptions fit inside their row")
    func optionRowGrowsToFitLongTitleAndDescription() {
        let option = AskOption(
            value: "trackpad",
            label: "Space bar trackpad \u{2192} arrow keys (Recommended) for moving the shell cursor",
            description: "Long-press the space bar and slide: sends \u{2190}/\u{2192} (and \u{2191}/\u{2193}) to the shell, like moving the cursor in a text field, without lifting the finger."
        )
        for density in [AskOptionDensity.inline, .expanded] {
            for isMultiSelect in [false, true] {
                let row = AskOptionChoiceRowView(density: density)
                row.apply(option: option, state: AskOptionState(isPicked: true, isMultiSelect: isMultiSelect, colors: .placeholder))
                let width: CGFloat = 300
                let height = row.systemLayoutSizeFitting(
                    CGSize(width: width, height: 0),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                ).height
                row.frame = CGRect(x: 0, y: 0, width: width, height: height)
                row.layoutIfNeeded()
                let labels = Self.labels(in: row).filter { !$0.isHidden && !($0.text ?? "").isEmpty }
                #expect(labels.count == 2)
                for label in labels {
                    let frame = label.convert(label.bounds, to: row)
                    let needed = label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude)).height
                    #expect(label.bounds.height >= needed - 0.5, "\(density) label clipped: \(label.bounds.height) < \(needed)")
                    #expect(frame.minY >= 0 && frame.maxY <= row.bounds.height, "\(density) label outside its row")
                }
            }
        }
    }

    private static func labels(in view: UIView) -> [UILabel] {
        view.subviews.flatMap { subview -> [UILabel] in
            (subview as? UILabel).map { [$0] } ?? labels(in: subview)
        }
    }

    // MARK: - Selection Mode

    @Test("Multi-select questions expose explicit selection mode hint")
    func multiSelectQuestionsExposeSelectionHint() {
        let request = Self.multiSelectOnlyRequest()
        let question = request.questions[0]
        #expect(AskCardShared.selectionModeHint(for: question) == "Pick any number")
    }

    @Test("Single-select questions do not expose multi-select hint")
    func singleSelectQuestionsDoNotExposeSelectionHint() {
        let request = Self.singleSelectRequest()
        let question = request.questions[0]
        #expect(AskCardShared.selectionModeHint(for: question) == nil)
    }

    // MARK: - Tap or pick

    private static func file(_ kind: ArtifactFile.Kind, _ name: String = "a.png") -> ArtifactFile {
        ArtifactFile(kind: kind, name: name, size: 1_000, path: "art/\(name)")
    }

    private static func ask(_ questions: [AskQuestion]) -> AskRequest {
        AskRequest(id: "ask", sessionId: "s", questions: questions, allowCustom: true, timeout: nil)
    }

    private static func question(
        _ id: String = "q", files: Bool = false, multiSelect: Bool = false
    ) -> AskQuestion {
        AskQuestion(
            id: id, question: "Which?",
            options: ["Leaf", "House"].map { AskOption(value: $0, label: $0, file: files ? file(.picture) : nil) },
            multiSelect: multiSelect
        )
    }

    @Test("A tap answers only a lone question with one plain pick and nothing typed")
    func tapAnswersOnlyAPlainLoneQuestion() {
        let plain = Self.question()
        #expect(AskAnswerStyle.of(plain, in: Self.ask([plain]), answer: nil) == .tap)
        #expect(AskAnswerStyle.of(plain, in: Self.ask([plain]), answer: .single("Leaf")) == .tap)
        #expect(AskAnswerStyle.of(plain, in: Self.ask([plain]), answer: .custom("Neither")) == .pick)
        let pictures = Self.question(files: true)
        #expect(AskAnswerStyle.of(pictures, in: Self.ask([pictures]), answer: nil) == .pick)
        let several = Self.question(multiSelect: true)
        #expect(AskAnswerStyle.of(several, in: Self.ask([several]), answer: nil) == .pick)
        #expect(AskAnswerStyle.of(plain, in: Self.ask([plain, Self.question("r")]), answer: nil) == .pick)
    }

    @Test("A tap keeps typed words as the pick's remark, and a second tap clears only the pick")
    func tapNeverDropsWords() {
        let question = Self.question()
        let request = Self.ask([question])
        var answers: [String: AskAnswer] = ["q": .custom("darker")]
        #expect(AskCardShared.handleOptionTap(question.options[1], question: question, in: request, answers: &answers) == .marked)
        #expect(answers["q"] == .remarked(["House"], remark: "darker"))
        #expect(AskCardShared.handleOptionTap(question.options[0], question: question, in: request, answers: &answers) == .marked)
        #expect(answers["q"] == .remarked(["Leaf"], remark: "darker"))
        #expect(AskCardShared.handleOptionTap(question.options[0], question: question, in: request, answers: &answers) == .marked)
        #expect(answers["q"] == .custom("darker"))
        answers["q"] = .remarked(["Leaf"], remark: "darker")
        _ = AskCardShared.handleOptionTap(question.options[0], question: question, in: request, clears: false, answers: &answers)
        #expect(answers["q"] == .remarked(["Leaf"], remark: "darker"), "Choose in the large view never takes a pick away")
    }

    @Test("A plain pick sends a lone question or goes on to the next; pictures and several picks wait")
    func tapOutcomes() {
        func outcome(_ question: AskQuestion, others: [AskQuestion] = []) -> AskCardShared.TapOutcome {
            var answers: [String: AskAnswer] = [:]
            return AskCardShared.handleOptionTap(
                question.options[0], question: question, in: Self.ask([question] + others), answers: &answers
            )
        }
        #expect(outcome(Self.question()) == .answered)
        #expect(outcome(Self.question(), others: [Self.question("r")]) == .answered)
        // Back on its page, the same answer goes on again instead of being taken away.
        var again: [String: AskAnswer] = ["q": .single("Leaf")]
        let plain = Self.question()
        #expect(AskCardShared.handleOptionTap(
            plain.options[0], question: plain, in: Self.ask([plain, Self.question("r")]), answers: &again
        ) == .answered)
        #expect(again["q"] == .single("Leaf"))
        #expect(outcome(Self.question(files: true)) == .marked)
        #expect(outcome(Self.question(files: true), others: [Self.question("r")]) == .marked)
        #expect(outcome(Self.question(multiSelect: true)) == .marked)
    }

    // MARK: - Tiles or rows

    @Test("Two or three pictures with short words are tiles; anything else is rows")
    func tilesOrRows() {
        func options(_ labels: [String], kind: ArtifactFile.Kind = .picture, why: String? = nil) -> [AskOption] {
            labels.map { AskOption(value: $0, label: $0, recommended: true, file: Self.file(kind), why: why) }
        }
        func arrangement(_ options: [AskOption], width: CGFloat = 338, category: UIContentSizeCategory = .large) -> AskOptionListView.Arrangement {
            AskOptionListView.arrangement(of: options, width: width, category: category)
        }
        let three = options(["Leaf", "Glass house", "Drop"], why: "Warmest, stands out on a dark Home Screen")
        #expect(arrangement(three) == .tiles)
        #expect(arrangement(three, width: 329) == .tiles, "a 393 pt phone")
        #expect(arrangement(three, width: 311) == .rows, "a 375 pt phone")
        #expect(arrangement(options(["Leaf", "Drop"], kind: .clip)) == .tiles)
        #expect(arrangement(three, category: .accessibilityMedium) == .rows)
        #expect(arrangement(three, width: 240) == .rows, "a word would not fit its tile")
        #expect(arrangement(options(["Leaf"])) == .rows)
        #expect(arrangement(options(["A", "B", "C", "D"])) == .rows)
        #expect(arrangement(options(["Leaf", "Plan"], kind: .document)) == .rows)
        #expect(arrangement(options(["Leaf", "A house of glass with a sun over it and plants inside", "Drop"])) == .rows)
    }

    @Test("A file row shows its whole link to the file")
    func fileRowLink() throws {
        let row = AskOptionChoiceRowView(density: .inline)
        row.apply(option: AskOption(value: "a", label: "Written plan", file: Self.file(.document, "plan.md")), state: AskOptionState(colors: .placeholder))
        row.frame = CGRect(origin: .zero, size: row.systemLayoutSizeFitting(
            CGSize(width: 338, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ))
        row.layoutIfNeeded()
        func labels(_ view: UIView) -> [UILabel] { (view as? UILabel).map { [$0] } ?? view.subviews.flatMap(labels) }
        let link = try #require(labels(row).first { $0.text?.hasPrefix("View details") == true })
        #expect(link.bounds.width >= link.intrinsicContentSize.width - 0.5)
        #expect(link.bounds.height < link.font.lineHeight * 1.5)
    }

    @Test("A row without a file is as high as its words")
    func plainRowHeight() {
        let row = AskOptionChoiceRowView(density: .inline)
        row.apply(option: AskOption(value: "a", label: "Now", why: "It is warm"), state: AskOptionState(style: .tap, colors: .placeholder))
        let height = row.systemLayoutSizeFitting(
            CGSize(width: 338, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height
        let insets = AskStyle.rowInsets(.inline)
        #expect(height <= AskStyle.label(.tap).lineHeight + AskStyle.reason(.inline).lineHeight + insets.top + insets.bottom + 2)
    }

    @Test("A clip seen large is the clip, not the page about it")
    func clipLarge() {
        func option(_ kind: ArtifactFile.Kind) -> AskOption {
            AskOption(value: "a", label: "Sunrise", detail: "[Open it](art/a b.mp4)", file: Self.file(kind, "a b.mp4"))
        }
        #expect(AskOptionDetailViewController.markdown(of: option(.clip)) == "![](art/a%20b.mp4)")
        #expect(AskOptionDetailViewController.markdown(of: option(.document)) == "[Open it](art/a b.mp4)")
    }

    @Test("A table or a PDF seen large leaves the option its name and reason", arguments: ["beds.csv", "plan.pdf"])
    func largeFileKeepsTheWords(name: String) async throws {
        let isTable = name.hasSuffix("csv")
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            context.beginPage()
            ("Beds" as NSString).draw(at: .zero)
        }
        let table = Data("Bed,Plants\nNorth,12\nEast,8\n".utf8)
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            return try mockBinaryResponse(contentType: isTable ? "text/csv" : "application/pdf", body: isTable ? table : pdf, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServerId: "sha256:large", apiClient: makeTestURLProtocolClient(host: "ask-large.test"))
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.traitOverrides.appRootEnvironment = root
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let option = AskOption(value: "a", label: "Counted beds", recommended: true, file: Self.file(.document, name), why: "Every bed with its plants")
        let detail = try #require(AskOptionDetailViewController.present(
            option: option, question: AskQuestion(id: "q", question: "Which?", options: [option], multiSelect: false), colors: .placeholder,
            resourceAccess: MarkdownResourceAccess(identity: .init(serverID: "sha256:large", workspaceID: "w", sessionID: "s")),
            isSelected: { _ in false }, from: presenter, onChoose: { _ in }
        ))
        func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) } }
        #expect(await waitForMainActorCondition(timeout: .seconds(8)) {
            window.layoutIfNeeded()
            return isTable ? !all(DelimitedTableRenderView.self, in: detail.view).isEmpty : all(ReviewCommentPDFView.self, in: detail.view).first?.document != nil
        }, "The file never showed")
        detail.view.layoutIfNeeded()
        for words in ["Counted beds", "Recommended \u{00B7} Every bed with its plants"] {
            let label = try #require(all(UILabel.self, in: detail.view).first { ($0.text ?? $0.attributedText?.string) == words }, "no \(words)")
            #expect(label.bounds.height >= label.font.lineHeight - 1, "\(words): \(label.bounds)")
        }
    }

    @Test("Words that grow after they were measured push the card, and are shown whole")
    func contextGrowsLater() async throws {
        let gate = AsyncGate()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300), format: format).pngData { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "s", workspaceID: "w", sessionID: "c", serverBaseURL: URL(string: "https://pi.test")),
            fetchWorkspaceFile: { _, _, _ in
                await gate.wait()
                return .modified(png, version: nil)
            }
        )
        let view = AskContextView(density: .inline)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        view.translatesAutoresizingMaskIntoConstraints = false
        root.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: root.view.topAnchor),
            view.leadingAnchor.constraint(equalTo: root.view.leadingAnchor),
            view.widthAnchor.constraint(equalToConstant: 338),
        ])
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }
        view.apply(markdown: "The bed:\n\n![](notes/\(UUID().uuidString).png)\n\nEnd.", isAgents: true, colors: .placeholder, resourceAccess: access)
        view.fit(width: 338)
        window.layoutIfNeeded()
        let before = view.bounds.height
        var told = 0
        view.onHeightChange = { told += 1 }
        await gate.open()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return view.bounds.height > before + 50
        })
        #expect(told > 0)
        let whole = view.measure(atWidth: 338) {
            view.systemLayoutSizeFitting(
                CGSize(width: 338, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        #expect(abs(whole - view.bounds.height) < 1)
    }

    @Test("The caption says which question it is, how many to pick, and when it was asked")
    func captions() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func asked(_ seconds: TimeInterval) -> AskQuestion {
            AskQuestion(id: "q", question: "Which?", options: [], multiSelect: false, askedAt: now.addingTimeInterval(-seconds))
        }
        func caption(_ request: AskRequest, page: Int = 0) -> String {
            AskCard.caption(of: request.questions[page], at: page, in: request, now: now)
        }
        #expect(caption(Self.ask([Self.question()])) == "Question")
        #expect(caption(Self.ask([asked(125)])) == "Question \u{00B7} 2m ago")
        #expect(caption(Self.ask([asked(125), Self.question(multiSelect: true)]), page: 1) == "Question 2 of 2 \u{00B7} Pick any number")
    }

    // MARK: - Page Count

    @Test("Single question single-select skips pager — 1 page")
    func singleQuestionSingleSelectPageCount() {
        let request = Self.singleSelectRequest()
        #expect(AskCard.pageCount(for: request) == 1)
    }

    @Test("Multi-question has one page per question")
    func multiQuestionPageCount() {
        let request = Self.multiQuestionRequest()
        #expect(AskCard.pageCount(for: request) == 2)
    }

    @Test("Single question multi-select stays on one page")
    func singleMultiSelectPageCount() {
        let request = Self.multiSelectOnlyRequest()
        #expect(AskCard.pageCount(for: request) == 1)
    }

    @Test("Page clamp keeps a same-id shorter replacement in bounds")
    func pageClampKeepsSameIdShorterReplacementInBounds() {
        let short = Self.singleSelectRequest()
        #expect(AskCard.clampedPage(0, for: short) == 0)
        #expect(AskCard.clampedPage(2, for: short) == 0)
        #expect(AskCard.clampedPage(-1, for: short) == 0)

        let multi = Self.multiQuestionRequest()
        #expect(AskCard.clampedPage(0, for: multi) == 0)
        #expect(AskCard.clampedPage(1, for: multi) == 1)
        #expect(AskCard.clampedPage(4, for: multi) == 1)
    }

    // MARK: - Telemetry

    @Test("Ask response event counts answers and carries no question or answer text")
    func askResponseEventIsBoundedAndContentFree() {
        let request = Self.multiQuestionRequest()
        let event = AskCard.responseEvent(
            request: request,
            answers: [
                "approach": .single("unit"),
                "frameworks": .multi(["jest", "vitest"]),
            ],
            result: .answered,
            surface: "inline",
            durationMs: 1_500
        )

        #expect(event.fieldValues["questions"] == 2)
        #expect(event.fieldValues["answered"] == 2)
        #expect(event.fieldValues["ignored"] == 0)
        #expect(event.fieldValues["multi_select_questions"] == 1)
        #expect(event.fieldValues["selected"] == 3)
        #expect(event.tagValues["result"] == "answered")
        #expect(event.tagValues["surface"] == "inline")
        #expect(event.tagValues.values.contains("unit") == false)
        #expect(event.tagValues.values.contains("jest") == false)
    }

    @Test("An ignored card counts every question as ignored")
    func ignoredCardCountsEveryQuestion() {
        let event = AskCard.responseEvent(
            request: Self.multiQuestionRequest(),
            answers: [:],
            result: .ignored,
            surface: "expanded",
            durationMs: 100
        )

        #expect(event.fieldValues["answered"] == 0)
        #expect(event.fieldValues["ignored"] == 2)
        #expect(event.tagValues["result"] == "ignored")
    }

    // MARK: - Delayed auto-advance

    @Test("Delayed follow-through advances exactly once from the scheduled page")
    func delayedFollowThroughAdvancesOnce() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-multi", page: 0, questionIDs: ["q1", "q2"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            page += 1
        }

        #expect(page == 0)
        await completeWait(delay, ticket: ticket)
        let advanced = await waitForMainActorCondition(timeout: .milliseconds(300)) { page == 1 }
        #expect(advanced)
        #expect(page == 1)

        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 1 }
        #expect(stayed)
    }

    @Test("Canceled auto-advance wait does not still execute after try?")
    func canceledWaitDoesNotAdvanceAfterTryQuestion() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .throwOnCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-multi", page: 0, questionIDs: ["q1", "q2"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            page += 1
        }
        controller.invalidate()

        let settled = await waitForMainActorCondition(timeout: .milliseconds(300)) {
            !delay.isPending(ticket)
        }
        #expect(settled)
        #expect(page == 0)

        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 0 }
        #expect(stayed)
    }

    @Test("Duplicate selections cannot skip a later question")
    func duplicateSelectionsCannotSkip() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-multi", page: 0, questionIDs: ["q1", "q2", "q3"])
        let first = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            if page < 2 { page += 1 }
        }
        let second = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            if page < 2 { page += 1 }
        }
        #expect(first != second)

        await completeWait(delay, ticket: first)
        await completeWait(delay, ticket: second)
        let advancedOnce = await waitForMainActorCondition(timeout: .milliseconds(300)) { page == 1 }
        #expect(advancedOnce)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 1 }
        #expect(stayed)
    }

    @Test("Newer Ignore page change is not overwritten by a pending auto-advance")
    func newerIgnoreWinsOverPendingAdvance() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-multi", page: 0, questionIDs: ["q1", "q2", "q3"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            page += 1
        }

        page = 1
        controller.noteIdentity(requestID: "ask-multi", page: 1, questionIDs: ["q1", "q2", "q3"])
        controller.invalidate()

        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 1 }
        #expect(stayed)
    }

    @Test("Newer explicit page navigation is not overwritten by a pending auto-advance")
    func newerPageNavigationWinsOverPendingAdvance() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-multi", page: 0, questionIDs: ["q1", "q2", "q3"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-multi",
            page: 0
        ) {
            page += 1
        }

        page = 2
        controller.noteIdentity(requestID: "ask-multi", page: 2, questionIDs: ["q1", "q2", "q3"])
        controller.invalidate()

        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 2 }
        #expect(stayed)
    }

    @Test("Request replacement cannot advance the new card")
    func requestReplacementCannotAdvanceNewCard() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-1", page: 0, questionIDs: ["q1", "q2"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-1",
            page: 0
        ) {
            page += 1
        }

        page = 0
        controller.noteIdentity(requestID: "ask-2", page: 0, questionIDs: ["n1"])
        controller.invalidate()

        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 0 }
        #expect(stayed)
    }

    @Test("Stale follow-through is ignored even if cancellation is swallowed")
    func staleFollowThroughIgnoredWhenCancellationIsSwallowed() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 0

        controller.noteIdentity(requestID: "ask-1", page: 0, questionIDs: ["q1", "q2"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-1",
            page: 0
        ) {
            page += 1
        }

        controller.noteIdentity(requestID: "ask-2", page: 0, questionIDs: ["n1"])
        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 0 }
        #expect(stayed)
    }

    @Test("Same-id question list change blocks a pending auto-advance")
    func sameIdQuestionListChangeBlocksPendingAdvance() async {
        let delay = AskInlineAutoAdvanceManualWait(mode: .ignoreCancellation)
        let controller = AskInlineAutoAdvanceController(wait: { try await delay.wait($0) })
        var page = 2

        controller.noteIdentity(requestID: "ask-1", page: 2, questionIDs: ["q1", "q2", "q3"])
        let ticket = await scheduleWhenWaitIsReady(
            controller,
            delay: delay,
            requestID: "ask-1",
            page: 2
        ) {
            page += 1
        }

        controller.noteIdentity(requestID: "ask-1", page: 0, questionIDs: ["only"])
        await completeWait(delay, ticket: ticket)
        let stayed = await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { page == 2 }
        #expect(stayed)
        #expect(AskCard.clampedPage(page, for: Self.singleSelectRequest()) == 0)
    }
}

@MainActor
final class AskInlineAutoAdvanceManualWait {
    struct Ticket: Equatable {
        let id: UInt64
    }

    enum Mode {
        case ignoreCancellation
        case throwOnCancellation
    }

    let mode: Mode
    private var nextID: UInt64 = 0
    private var continuations: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private(set) var lastRegistered: Ticket?

    init(mode: Mode) {
        self.mode = mode
    }

    func isPending(_ ticket: Ticket) -> Bool {
        continuations[ticket.id] != nil
    }

    func wait(_ duration: Duration) async throws {
        _ = duration
        let ticket = Ticket(id: nextID)
        nextID += 1
        lastRegistered = ticket
        let throwOnCancel = mode == .throwOnCancellation
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                continuations[ticket.id] = continuation
            }
        } onCancel: {
            guard throwOnCancel else { return }
            Task { @MainActor in
                self.fail(ticket)
            }
        }
    }

    func complete(_ ticket: Ticket) {
        guard let continuation = continuations.removeValue(forKey: ticket.id) else { return }
        continuation.resume(returning: ())
    }

    func fail(_ ticket: Ticket) {
        guard let continuation = continuations.removeValue(forKey: ticket.id) else { return }
        continuation.resume(throwing: CancellationError())
    }
}

@MainActor
private func scheduleWhenWaitIsReady(
    _ controller: AskInlineAutoAdvanceController,
    delay: AskInlineAutoAdvanceManualWait,
    requestID: String,
    page: Int,
    advance: @escaping @MainActor () -> Void
) async -> AskInlineAutoAdvanceManualWait.Ticket {
    let previous = delay.lastRegistered
    controller.schedule(requestID: requestID, page: page, advance: advance)
    let started = await waitForMainActorCondition(timeout: .milliseconds(300)) {
        guard let latest = delay.lastRegistered, latest != previous else { return false }
        return delay.isPending(latest)
    }
    #expect(started, "Expected a new injected auto-advance wait to register")
    return delay.lastRegistered ?? AskInlineAutoAdvanceManualWait.Ticket(id: .max)
}

@MainActor
private func completeWait(
    _ delay: AskInlineAutoAdvanceManualWait,
    ticket: AskInlineAutoAdvanceManualWait.Ticket
) async {
    delay.complete(ticket)
}
