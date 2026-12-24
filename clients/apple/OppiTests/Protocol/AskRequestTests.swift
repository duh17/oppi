import Foundation
import Testing
@testable import Oppi

@Suite("AskRequest")
struct AskRequestTests {

    // MARK: - ServerMessage Decoding

    @Test func decodesSingleQuestionAsk() throws {
        let json = """
        {
            "type": "extension_ui_request",
            "id": "ask-1",
            "sessionId": "s1",
            "method": "ask",
            "questions": [
                {
                    "id": "approach",
                    "question": "What testing approach?",
                    "options": [
                        {"value": "unit", "label": "Unit tests", "description": "Fast, isolated"},
                        {"value": "integration", "label": "Integration tests"}
                    ]
                }
            ],
            "allowCustom": true,
            "timeout": 120000
        }
        """
        let msg = try ServerMessage.decode(from: json)
        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg)")
            return
        }
        #expect(req.id == "ask-1")
        #expect(req.method == "ask")
        #expect(req.askQuestions?.count == 1)
        #expect(req.allowCustom == true)
        #expect(req.timeout == 120000)

        let q = try #require(req.askQuestions?.first)
        #expect(q.id == "approach")
        #expect(q.question == "What testing approach?")
        #expect(q.options.count == 2)
        #expect(q.multiSelect == false) // default
        #expect(q.options[0].value == "unit")
        #expect(q.options[0].label == "Unit tests")
        #expect(q.options[0].description == "Fast, isolated")
        #expect(q.options[1].description == nil) // missing optional
    }

    @Test func decodesQuestionContextAndOptionDetail() throws {
        let json = """
        {
            "type": "extension_ui_request",
            "id": "ask-ctx",
            "sessionId": "s1",
            "method": "ask",
            "questions": [
                {
                    "id": "layout",
                    "question": "Which settings layout?",
                    "context": "Settings grew to 40 rows.\\n\\n![Now](shots/now.png)",
                    "options": [
                        {"value": "tabs", "label": "Tabs", "detail": "## Tabs\\n\\n[Mockup](mockups/tabs.html)"},
                        {"value": "list", "label": "List", "detail": "  \\n "},
                        {"value": "split", "label": "Split"}
                    ]
                }
            ]
        }
        """
        guard case .extensionUIRequest(let req) = try ServerMessage.decode(from: json) else {
            Issue.record("Expected .extensionUIRequest")
            return
        }
        let q = try #require(req.askQuestions?.first)
        #expect(q.context == "Settings grew to 40 rows.\n\n![Now](shots/now.png)")
        #expect(q.contextMarkdown == q.context)
        #expect(q.options[0].detailMarkdown == "## Tabs\n\n[Mockup](mockups/tabs.html)")
        // A blank detail is no detail: the option selects on tap as before.
        #expect(q.options[1].detail != nil)
        #expect(q.options[1].detailMarkdown == nil)
        #expect(q.options[2].detail == nil)
    }

    @Test func decodesFilesRecommendationAndTime() throws {
        let json = """
        {"id":"q","question":"Which?","at":1791650100000,"options":[
          {"value":"a","label":"Leaf","description":"Recommended \\u00b7 Reads best","recommended":true,"why":"Reads best",
           "file":{"kind":"picture","name":"leaf.png","size":2048,"path":".oppi-asked/r/0/0/leaf.png"}},
          {"value":"b","label":"Hologram","description":"Spins","file":{"kind":"hologram","name":"b.holo","size":1,"path":"b.holo"}},
          {"value":"c","label":"Neither","why":""}
        ]}
        """
        let question = try JSONDecoder().decode(AskQuestion.self, from: Data(json.utf8))
        #expect(question.askedAt == Date(timeIntervalSince1970: 1_791_650_100))
        let options = question.options
        #expect(options[0].recommended && options[0].reason == "Reads best", "the reason alone, not the line for older apps")
        #expect(options[0].file == ArtifactFile(kind: .picture, name: "leaf.png", size: 2_048, path: ".oppi-asked/r/0/0/leaf.png"))
        #expect(!options[1].recommended && options[1].reason == "Spins")
        #expect(options[1].file?.kind == .file, "a kind from a newer server is a file that opens")
        #expect(options[2].reason == nil)
    }

    @Test func decodesMultiQuestionMixedSelect() throws {
        let json = """
        {
            "type": "extension_ui_request",
            "id": "ask-2",
            "sessionId": "s1",
            "method": "ask",
            "questions": [
                {
                    "id": "approach",
                    "question": "Testing approach?",
                    "options": [
                        {"value": "unit", "label": "Unit"},
                        {"value": "both", "label": "Both"}
                    ],
                    "multiSelect": false
                },
                {
                    "id": "frameworks",
                    "question": "Which frameworks?",
                    "options": [
                        {"value": "jest", "label": "Jest"},
                        {"value": "vitest", "label": "Vitest"},
                        {"value": "playwright", "label": "Playwright"}
                    ],
                    "multiSelect": true
                }
            ],
            "allowCustom": false
        }
        """
        let msg = try ServerMessage.decode(from: json)
        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg)")
            return
        }
        #expect(req.askQuestions?.count == 2)
        #expect(req.allowCustom == false)

        let q1 = try #require(req.askQuestions?[0])
        #expect(q1.id == "approach")
        #expect(q1.multiSelect == false)

        let q2 = try #require(req.askQuestions?[1])
        #expect(q2.id == "frameworks")
        #expect(q2.multiSelect == true)
        #expect(q2.options.count == 3)
    }

    @Test func decodesWithMissingOptionalFields() throws {
        // No description, no multiSelect, no allowCustom, no timeout
        let json = """
        {
            "type": "extension_ui_request",
            "id": "ask-3",
            "sessionId": "s1",
            "method": "ask",
            "questions": [
                {
                    "id": "q1",
                    "question": "Pick one",
                    "options": [
                        {"value": "a", "label": "A"},
                        {"value": "b", "label": "B"}
                    ]
                }
            ]
        }
        """
        let msg = try ServerMessage.decode(from: json)
        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg)")
            return
        }
        #expect(req.askQuestions?.count == 1)
        #expect(req.allowCustom == nil)
        #expect(req.timeout == nil)

        let q = try #require(req.askQuestions?.first)
        #expect(q.multiSelect == false) // defaults to false
        #expect(q.options[0].description == nil)
    }

    @Test func unknownFieldsIgnored() throws {
        // Forward compatibility: extra fields in questions/options don't break decoding
        let json = """
        {
            "type": "extension_ui_request",
            "id": "ask-4",
            "sessionId": "s1",
            "method": "ask",
            "futureTopLevel": true,
            "questions": [
                {
                    "id": "q1",
                    "question": "Pick",
                    "options": [
                        {"value": "a", "label": "A", "icon": "star", "color": "#ff0000"}
                    ],
                    "futureField": 42
                }
            ]
        }
        """
        let msg = try ServerMessage.decode(from: json)
        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg)")
            return
        }
        #expect(req.askQuestions?.count == 1)
        #expect(req.askQuestions?.first?.options.first?.value == "a")
    }

    @Test func genericSelectDecodesWithoutAskQuestions() throws {
        // method: "select" keeps the raw Pi extension UI fields separate from askQuestions.
        let json = """
        {"type":"extension_ui_request","id":"ext1","sessionId":"s1","method":"select","title":"Choose","options":["A","B"]}
        """
        let msg = try ServerMessage.decode(from: json)
        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg)")
            return
        }
        #expect(req.method == "select")
        #expect(req.askQuestions == nil)
        #expect(req.options == ["A", "B"])
    }

    // MARK: - AskRequest Model

    @Test func askRequestEquatable() {
        let q = AskQuestion(
            id: "q1",
            question: "Pick",
            options: [AskOption(value: "a", label: "A")],
            multiSelect: false
        )
        let r1 = AskRequest(id: "r1", sessionId: "s1", questions: [q], allowCustom: true, timeout: nil)
        let r2 = AskRequest(id: "r1", sessionId: "s1", questions: [q], allowCustom: true, timeout: nil)
        #expect(r1 == r2)
    }

    @Test func askQuestionIdentifiable() {
        let q = AskQuestion(
            id: "unique-id",
            question: "test",
            options: [],
            multiSelect: false
        )
        #expect(q.id == "unique-id")
    }

    @Test func extensionSelectInlineAskExtractsOptionDescriptions() {
        let request = ExtensionUIRequest(
            id: "ext-approval",
            sessionId: "s1",
            method: "select",
            title: """
            Touch approval extension

            This changes the native extension approval path.

            Tool: bash
            Input: {"command":"npm test"}

            Allow this tool call?

              Allow once: Run this tool call now
              Deny: Block the tool call
            """,
            options: ["Allow once", "Deny"]
        )

        let ask = request.inlineAskRequest

        #expect(ask?.questions.first?.question.contains("Touch approval extension") == true)
        #expect(ask?.questions.first?.question.contains("Allow once: Run this tool call now") == false)
        #expect(ask?.questions.first?.options[0].description == "Run this tool call now")
        #expect(ask?.questions.first?.options[1].description == "Block the tool call")
    }

    @Test func extensionTitleIsCarriedSeparatelyOnlyWhenAMessageFollowsIt() {
        let withMessage = ExtensionUIRequest(
            id: "a", sessionId: "s1", method: "confirm", title: "Delete?\n\nThe draft", message: "Details"
        ).inlineAskRequest?.questions.first
        let titleOnly = ExtensionUIRequest(
            id: "b", sessionId: "s1", method: "confirm", title: "Delete?\n\nThe draft"
        ).inlineAskRequest?.questions.first

        #expect(withMessage?.title == "Delete?\n\nThe draft")
        #expect(withMessage?.question == "Delete?\n\nThe draft\n\nDetails")
        #expect(titleOnly?.title == nil)
    }

    @Test func extensionSelectInlineAskKeepsMarkdownMessageWholeUnderItsTitle() {
        let message = """
        Instructions changed

        **Instructions**
        ```diff
        - Review carefully.
        + QA-APPLIED-YES
        ```

        Details: PATCH /agents/KQdEFkKi
        """
        let request = ExtensionUIRequest(
            id: "ext-markdown",
            sessionId: "s1",
            method: "select",
            title: "Change Agent?",
            options: ["Apply Change", "Cancel"],
            message: message
        )

        let question = request.inlineAskRequest?.questions.first

        #expect(question?.question == "Change Agent?\n\n" + message)
        #expect(question?.options.map(\.value) == ["Apply Change", "Cancel"])
        #expect(question?.options.compactMap(\.description).isEmpty == true)
    }

    @Test func extensionSelectInlineAskPreservesIndentedOptionLikePromptContent() {
        let request = ExtensionUIRequest(
            id: "ext-permission",
            sessionId: "s1",
            method: "select",
            title: """
            Review this command before allowing it.

            Input:
              cat <<'EOF'
              Deny: this is command input, not an answer description
              EOF

            Allow this tool call?

              Allow once: Run this tool call now
              Deny: Block the tool call
            """,
            options: ["Allow once", "Deny"]
        )

        let ask = request.inlineAskRequest
        let question = ask?.questions.first?.question ?? ""

        #expect(question.contains("Deny: this is command input, not an answer description"))
        #expect(question.contains("Allow once: Run this tool call now") == false)
        #expect(ask?.questions.first?.options[0].description == "Run this tool call now")
        #expect(ask?.questions.first?.options[1].description == "Block the tool call")
    }

    @Test func extensionSelectInlineResponseMapsSingleAnswerToValue() throws {
        let request = ExtensionUIRequest(
            id: "select-1",
            sessionId: "s1",
            method: "select",
            options: ["A", "B"]
        )

        let ask = try #require(request.askRequest)
        let payload = try #require(ask.responsePayload(from: [
            ExtensionUIRequest.inlineQuestionId: .single("B"),
        ]))

        #expect(ask.responseEncoding == .extensionSelect)
        #expect(payload == ExtensionUIResponsePayload(value: "B"))
    }

    @Test func extensionSelectInlineResponseCancelsWhenMissingAnswer() throws {
        let request = ExtensionUIRequest(
            id: "select-2",
            sessionId: "s1",
            method: "select",
            options: ["A", "B"]
        )

        let ask = try #require(request.askRequest)
        let payload = try #require(ask.responsePayload(from: [:]))

        #expect(ask.responseEncoding == .extensionSelect)
        #expect(payload == .cancelled)
    }

    @Test func extensionConfirmPreservesStructuredLongApprovalDetails() throws {
        let prompt = "Review **all** changes.\n\n```sh\nrm -rf /not-executed\n```" + String(repeating: "x", count: 770)
        let request = ExtensionUIRequest(
            id: "confirm-details",
            sessionId: "s1",
            method: "confirm",
            title: "Approve Oppi command",
            message: """
            Create or modify Oppi state with session create.

            ## Command

            ```text
            oppi session create
            ```

            ## Workspace

            ```text
            zs1JP9sA
            ```

            ## Prompt

            ````text
            \(prompt)
            ````
            """
        )

        let ask = try #require(request.inlineAskRequest)
        let question = try #require(ask.questions.first?.question)

        #expect(question.contains("## Command"))
        #expect(question.contains("## Workspace"))
        #expect(question.contains("## Prompt"))
        #expect(question.contains(prompt))
        #expect(ask.responseEncoding == .extensionConfirm)
    }

    @Test func indentedApprovalBodyPreservesFenceOnlyContent() {
        let blocks = parseCommonMark("""
        ## Prompt

            ```
            ~~~
        """)

        #expect(blocks.contains { block in
            if case .codeBlock(_, let code) = block {
                return code == "```\n~~~"
            }
            return false
        })
    }

    @Test func extensionConfirmInlineResponseMapsConfirmAndCancel() throws {
        let request = ExtensionUIRequest(id: "confirm-1", sessionId: "s1", method: "confirm")
        let ask = try #require(request.askRequest)

        let confirmed = try #require(ask.responsePayload(from: [
            ExtensionUIRequest.inlineQuestionId: .single(ExtensionUIRequest.confirmValue),
        ]))
        let cancelled = try #require(ask.responsePayload(from: [
            ExtensionUIRequest.inlineQuestionId: .single(ExtensionUIRequest.cancelValue),
        ]))

        #expect(ask.responseEncoding == .extensionConfirm)
        #expect(confirmed == ExtensionUIResponsePayload(confirmed: true))
        #expect(cancelled == .cancelled)
    }

    @Test func extensionInputInlineResponseMapsTextAnswersToValue() throws {
        let request = ExtensionUIRequest(id: "input-1", sessionId: "s1", method: "input")
        let ask = try #require(request.askRequest)

        let custom = try #require(ask.responsePayload(from: [
            ExtensionUIRequest.inlineQuestionId: .custom("custom text"),
        ]))
        let single = try #require(ask.responsePayload(from: [
            ExtensionUIRequest.inlineQuestionId: .single("single text"),
        ]))

        #expect(ask.responseEncoding == .extensionInput)
        #expect(custom == ExtensionUIResponsePayload(value: "custom text"))
        #expect(single == ExtensionUIResponsePayload(value: "single text"))
    }

    @Test func extensionInputInlineResponseCancelsWhenMissingText() throws {
        let request = ExtensionUIRequest(id: "input-2", sessionId: "s1", method: "input")

        let ask = try #require(request.askRequest)
        let payload = try #require(ask.responsePayload(from: [:]))

        #expect(ask.responseEncoding == .extensionInput)
        #expect(payload == .cancelled)
    }

    @Test func extensionEditorDoesNotProduceInlineResponsePayload() {
        let request = ExtensionUIRequest(id: "editor-1", sessionId: "s1", method: "editor")

        #expect(request.nativePresentation == .editorSheet)
        #expect(request.askRequest == nil)
        #expect(request.inlineAskRequest == nil)
    }

    @Test func extensionDialogPresentationKeepsStandardPromptsInlineAndEditorSheet() {
        let ask = ExtensionUIRequest(
            id: "ask-1",
            sessionId: "s1",
            method: "ask",
            askQuestions: [
                AskQuestion(id: "q1", question: "Proceed?", options: [
                    AskOption(value: "yes", label: "Yes"),
                ], multiSelect: false),
            ],
            allowCustom: false
        )
        let select = ExtensionUIRequest(id: "select-1", sessionId: "s1", method: "select", options: ["A"])
        let confirm = ExtensionUIRequest(id: "confirm-1", sessionId: "s1", method: "confirm")
        let input = ExtensionUIRequest(id: "input-1", sessionId: "s1", method: "input")
        let editor = ExtensionUIRequest(id: "editor-1", sessionId: "s1", method: "editor")
        let emptySelect = ExtensionUIRequest(id: "empty-select", sessionId: "s1", method: "select", options: [])
        let future = ExtensionUIRequest(id: "future-1", sessionId: "s1", method: "futureForm")

        #expect(ask.nativePresentation == .askCard)
        #expect(ask.askRequest?.id == "ask-1")
        #expect(ask.askRequest?.allowCustom == false)
        #expect(ask.askRequest?.responseEncoding == .ask)
        #expect(ask.inlineAskRequest == nil)

        #expect(select.nativePresentation == .inlineAskCard)
        #expect(select.askRequest?.responseEncoding == .extensionSelect)
        #expect(confirm.nativePresentation == .inlineAskCard)
        #expect(confirm.askRequest?.responseEncoding == .extensionConfirm)
        #expect(input.nativePresentation == .inlineAskCard)
        #expect(input.askRequest?.responseEncoding == .extensionInput)

        #expect(editor.nativePresentation == .editorSheet)
        #expect(editor.askRequest == nil)
        #expect(editor.inlineAskRequest == nil)

        #expect(emptySelect.nativePresentation == .fallbackSheet)
        #expect(emptySelect.askRequest == nil)
        #expect(emptySelect.inlineAskRequest == nil)

        #expect(future.nativePresentation == .fallbackSheet)
        #expect(future.askRequest == nil)
        #expect(future.inlineAskRequest == nil)
    }

    // MARK: - Router Integration

    @Test @MainActor func routerRoutesAskToAskRequestStore() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let request = ExtensionUIRequest(
            id: "ask-r1",
            sessionId: "s1",
            method: "ask",
            timeout: 60000,
            askQuestions: [
                AskQuestion(id: "q1", question: "Pick one", options: [
                    AskOption(value: "a", label: "A"),
                    AskOption(value: "b", label: "B"),
                ], multiSelect: false),
            ],
            allowCustom: true
        )

        let message = ServerMessage.extensionUIRequest(request)
        conn.handleActiveSessionUI(message, sessionId: "s1")

        let pendingAsk = conn.askRequestStore.pending(for: "s1")
        #expect(pendingAsk != nil)
        #expect(pendingAsk?.id == "ask-r1")
        #expect(pendingAsk?.questions.count == 1)
        #expect(pendingAsk?.allowCustom == true)
        #expect(pendingAsk?.timeout == 60000)
        // Generic dialog should NOT be set
        #expect(conn.activeExtensionDialog == nil)
    }

    @Test @MainActor func routerRoutesSelectToAskRequestStore() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let request = ExtensionUIRequest(
            id: "ext-1",
            sessionId: "s1",
            method: "select",
            title: "Choose",
            options: ["A", "B"]
        )

        let message = ServerMessage.extensionUIRequest(request)
        conn.handleActiveSessionUI(message, sessionId: "s1")

        let pendingAsk = conn.askRequestStore.pending(for: "s1")
        #expect(pendingAsk?.id == "ext-1")
        #expect(pendingAsk?.responseEncoding == .extensionSelect)
        #expect(conn.activeExtensionDialog == nil)
    }

    @Test @MainActor func disconnectClearsFocusedSessionAndPreservesPendingAsk() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let ask = AskRequest(
            id: "ask-1",
            sessionId: "s1",
            questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        conn.askRequestStore.set(ask, for: "s1")

        conn.disconnectSession()

        #expect(conn.focusedSessionId == nil)
        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-1")
    }

    @Test @MainActor func disconnectPreservesPendingAskForRestore() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let ask = AskRequest(
            id: "ask-stash",
            sessionId: "s1",
            questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        conn.askRequestStore.set(ask, for: "s1")

        conn.disconnectSession()

        #expect(conn.focusedSessionId == nil)
        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-stash")
    }

    @Test @MainActor func focusSessionRestoresPendingAsk() {
        let conn = ServerConnection()
        let ask = AskRequest(
            id: "ask-pending",
            sessionId: "s1",
            questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        conn.askRequestStore.set(ask, for: "s1")

        conn.focusSession("s1")

        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-pending")
    }

    @Test @MainActor func focusSessionPreservesPreviousAskAndStopsWatchdogOnHandoff() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let firstAsk = AskRequest(
            id: "ask-s1",
            sessionId: "s1",
            questions: [AskQuestion(id: "q1", question: "Q1", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        let secondAsk = AskRequest(
            id: "ask-s2",
            sessionId: "s2",
            questions: [AskQuestion(id: "q2", question: "Q2", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )

        conn.askRequestStore.set(firstAsk, for: "s1")
        conn.askRequestStore.set(secondAsk, for: "s2")
        conn.handleActiveSessionUI(.agentStart, sessionId: "s1")

        #expect(conn.silenceWatchdog.lastEventTime != nil)

        conn.focusSession("s2")

        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-s1")
        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-s2")
        #expect(conn.silenceWatchdog.lastEventTime == nil)
    }

    @Test @MainActor func routeStreamMessageStoresAskForInactiveSession() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("active")

        let (_, continuation) = AsyncStream<SessionStreamEvent>.makeStream()
        conn.sessionEventContinuations["s2"] = continuation

        let request = ExtensionUIRequest(
            id: "ask-other",
            sessionId: "s2",
            method: "ask",
            askQuestions: [AskQuestion(id: "q1", question: "Other?", options: [
                AskOption(value: "a", label: "A"),
            ], multiSelect: false)],
            allowCustom: true
        )

        conn.routeStreamMessage(StreamMessage(
            sessionId: "s2",
            seq: 1,
            currentSeq: nil,
            message: .extensionUIRequest(request)
        ))

        #expect(conn.askRequestStore.pending(for: "active") == nil)
        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-other")
    }

    @Test @MainActor func inactiveTerminalMessagesClearPendingAskForInactiveSession() {
        let terminalMessages: [ServerMessage] = [
            .stopConfirmed(source: .user, reason: nil),
            .sessionEnded(reason: "done"),
        ]

        for message in terminalMessages {
            let conn = ServerConnection()
            conn._setActiveSessionIdForTesting("active")

            let ask = AskRequest(
                id: "ask-stale",
                sessionId: "s2",
                questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
                allowCustom: true,
                timeout: nil
            )
            conn.askRequestStore.set(ask, for: "s2")

            conn.routeStreamMessage(StreamMessage(
                sessionId: "s2",
                seq: 1,
                currentSeq: nil,
                message: message
            ))

            #expect(conn.askRequestStore.pending(for: "s2") == nil)

            conn.focusSession("s2")
            #expect(conn.askRequestStore.pending(for: "s2") == nil)
        }
    }

    @Test @MainActor func inactiveTerminalMessagesClearStashedExtensionDialog() {
        let terminalMessages: [ServerMessage] = [
            .stopConfirmed(source: .user, reason: nil),
            .sessionEnded(reason: "done"),
        ]

        for message in terminalMessages {
            let conn = ServerConnection()
            conn._setActiveSessionIdForTesting("active")

            conn.extensionDialogs.enqueue(ExtensionUIRequest(
                id: "editor-stale",
                sessionId: "s2",
                method: "editor",
                title: "Edit"
            ), for: "s2")

            conn.routeStreamMessage(StreamMessage(
                sessionId: "s2",
                seq: 1,
                currentSeq: nil,
                message: message
            ))

            #expect(!conn.extensionDialogs.hasPending(for: "s2"))

            conn.focusSession("s2")
            #expect(conn.activeExtensionDialog == nil)
        }
    }

    @Test @MainActor func inactiveReadyStatePreservesPendingAskForInactiveSession() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("active")
        conn.sessionStore.upsert(makeTestSession(id: "s2", status: .busy))

        let ask = AskRequest(
            id: "ask-state",
            sessionId: "s2",
            questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        conn.askRequestStore.set(ask, for: "s2")

        conn.routeStreamMessage(StreamMessage(
            sessionId: "s2",
            seq: 1,
            currentSeq: nil,
            message: .state(session: makeTestSession(id: "s2", status: .ready))
        ))

        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-state")

        conn.focusSession("s2")
        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-state")
    }

    @Test @MainActor func inactiveStoppedStateClearsPendingAsk() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("active")
        conn.sessionStore.upsert(makeTestSession(id: "s2", status: .busy))

        let ask = AskRequest(
            id: "ask-state",
            sessionId: "s2",
            questions: [AskQuestion(id: "q1", question: "Q", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        conn.askRequestStore.set(ask, for: "s2")

        conn.routeStreamMessage(StreamMessage(
            sessionId: "s2",
            seq: 1,
            currentSeq: nil,
            message: .state(session: makeTestSession(id: "s2", status: .stopped))
        ))

        #expect(conn.askRequestStore.pending(for: "s2") == nil)

        conn.focusSession("s2")
        #expect(conn.askRequestStore.pending(for: "s2") == nil)
    }

    @Test @MainActor func secondAskWaitsBehindFirst() {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")

        let first = ExtensionUIRequest(
            id: "ask-1",
            sessionId: "s1",
            method: "ask",
            askQuestions: [AskQuestion(id: "q1", question: "First?", options: [
                AskOption(value: "a", label: "A"),
            ], multiSelect: false)],
            allowCustom: true
        )
        conn.handleActiveSessionUI(.extensionUIRequest(first), sessionId: "s1")
        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-1")

        let second = ExtensionUIRequest(
            id: "ask-2",
            sessionId: "s1",
            method: "ask",
            askQuestions: [AskQuestion(id: "q2", question: "Second?", options: [
                AskOption(value: "b", label: "B"),
            ], multiSelect: false)],
            allowCustom: false
        )
        conn.handleActiveSessionUI(.extensionUIRequest(second), sessionId: "s1")
        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-1")

        conn.clearAskRequest(id: "ask-1")

        #expect(conn.askRequestStore.pending(for: "s1")?.id == "ask-2")
        #expect(conn.askRequestStore.pending(for: "s1")?.allowCustom == false)
    }

    @Test @MainActor func extensionUIResponseClearsOnlyAnsweredInlineAsk() async throws {
        let conn = ServerConnection()
        conn._setActiveSessionIdForTesting("s1")
        conn._sendMessageForTesting = { _ in }

        let first = ExtensionUIRequest(
            id: "select-1",
            sessionId: "s1",
            method: "select",
            title: "First URL",
            options: ["Approve once", "Deny"]
        )
        let second = ExtensionUIRequest(
            id: "select-2",
            sessionId: "s1",
            method: "select",
            title: "Second URL",
            options: ["Approve once", "Deny"]
        )

        conn.handleActiveSessionUI(.extensionUIRequest(first), sessionId: "s1")
        conn.handleActiveSessionUI(.extensionUIRequest(second), sessionId: "s1")
        #expect(conn.askRequestStore.pending(for: "s1")?.id == "select-1")

        try await conn.respondToExtensionUI(
            id: "select-1",
            sessionId: "s1",
            payload: ExtensionUIResponsePayload(value: "Approve once")
        )

        #expect(conn.askRequestStore.pending(for: "s1")?.id == "select-2")
    }

    @Test func dialogSnapshotInjectsSessionAndWorkspaceIds() throws {
        let json = """
        {
            "id": "ask-1",
            "method": "ask",
            "questions": [
                {
                    "id": "q",
                    "question": "Which?",
                    "options": [{"value": "a", "label": "A"}]
                }
            ],
            "allowCustom": false,
            "timeout": 1000
        }
        """
        let snapshot = try JSONDecoder().decode(ExtensionUIRequest.DialogSnapshot.self, from: Data(json.utf8))
        let request = ExtensionUIRequest.fromDialogSnapshot(
            snapshot,
            sessionId: "child-1",
            workspaceId: "ws-1"
        )
        let ask = try #require(request.askRequest)

        #expect(request.sessionId == "child-1")
        #expect(request.workspaceId == "ws-1")
        #expect(ask.sessionId == "child-1")
        #expect(ask.workspaceId == "ws-1")
        #expect(ask.questions.first?.question == "Which?")
        #expect(ask.allowCustom == false)
        #expect(ask.timeout == 1000)
    }

    @Test @MainActor func sessionDialogsSnapshotHydratesAskWithoutLiveStream() {
        let conn = ServerConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1", status: .stopped))

        conn.applySessionDialogsSnapshot(
            sessionId: "s2",
            workspaceId: "w1",
            dialogs: [
                ExtensionUIRequest.DialogSnapshot(
                    id: "ask-hydrated",
                    method: "ask",
                    timeout: 5_000,
                    questions: [
                        AskQuestion(
                            id: "q1",
                            question: "What next?",
                            options: [AskOption(value: "a", label: "A")],
                            multiSelect: false
                        ),
                    ],
                    allowCustom: true
                ),
            ]
        )

        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-hydrated")
        #expect(conn.askRequestStore.pending(for: "s2")?.questions.first?.question == "What next?")
    }

    @Test @MainActor func sessionDialogsSnapshotEmptyClearsOnlyThatSession() {
        let conn = ServerConnection()
        conn.askRequestStore.set(
            AskRequest(
                id: "keep",
                sessionId: "s1",
                questions: [AskQuestion(id: "q", question: "Keep?", options: [], multiSelect: false)],
                allowCustom: true,
                timeout: nil
            ),
            for: "s1"
        )
        conn.askRequestStore.set(
            AskRequest(
                id: "drop",
                sessionId: "s2",
                questions: [AskQuestion(id: "q", question: "Drop?", options: [], multiSelect: false)],
                allowCustom: true,
                timeout: nil
            ),
            for: "s2"
        )

        conn.applySessionDialogsSnapshot(sessionId: "s2", workspaceId: "w1", dialogs: [])

        #expect(conn.askRequestStore.pending(for: "s1")?.id == "keep")
        #expect(conn.askRequestStore.pending(for: "s2") == nil)
    }

    @Test @MainActor func sessionDialogsHydrateLoadsAskWhenStoreIsEmpty() async {
        let conn = ServerConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1", status: .stopped))
        conn._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(
                dialogs: [
                    ExtensionUIRequest.DialogSnapshot(
                        id: "ask-rest",
                        method: "ask",
                        questions: [
                            AskQuestion(
                                id: "q1",
                                question: "From REST?",
                                options: [],
                                multiSelect: false
                            ),
                        ],
                        allowCustom: true
                    ),
                ],
                serverNow: 1
            )
        }

        await conn.hydrateSessionDialogs(sessionId: "s2")

        #expect(conn.askRequestStore.pending(for: "s2")?.id == "ask-rest")
        #expect(conn.askRequestStore.pending(for: "s2")?.questions.first?.question == "From REST?")
    }

    @Test @MainActor func sessionDialogsHydrateFailurePreservesInMemoryAsk() async {
        let conn = ServerConnection()
        conn.askRequestStore.set(
            AskRequest(
                id: "live-ask",
                sessionId: "s2",
                questions: [AskQuestion(id: "q", question: "Stay?", options: [], multiSelect: false)],
                allowCustom: true,
                timeout: nil
            ),
            for: "s2"
        )
        conn._getSessionDialogsForTesting = { _ in
            throw APIError.server(status: 500, message: "dialogs unavailable")
        }

        await conn.hydrateSessionDialogs(sessionId: "s2")

        #expect(conn.askRequestStore.pending(for: "s2")?.id == "live-ask")
    }

    @Test @MainActor func externalSessionOpenFocusesAndHydratesAskWithoutLiveStream() async {
        let conn = ServerConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1", status: .stopped))
        var prepared: [String] = []
        conn._onPrepareForSessionReentryForTesting = { prepared.append($0) }
        conn._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(
                dialogs: [
                    ExtensionUIRequest.DialogSnapshot(
                        id: "ask-open",
                        method: "ask",
                        questions: [
                            AskQuestion(
                                id: "q1",
                                question: "Visible after tap?",
                                options: [],
                                multiSelect: false
                            ),
                        ],
                        allowCustom: true
                    ),
                ],
                serverNow: 1
            )
        }

        await conn.prepareExternalSessionOpen(sessionId: "s2")

        #expect(prepared == ["s2"])
        #expect(conn.focusedSessionId == "s2")
        #expect(conn.sessionStore.activeSessionId == "s2")
        #expect(ChatViewController.resolvedComposerAskRequest(
            conn.askRequestStore.pending(for: "s2"),
            hasReviewComment: false
        )?.id == "ask-open")
    }

    @Test @MainActor func externalSessionOpenRefreshesBusyJSONConnectsStreamAndShowsAsk() async {
        let (conn, _) = await makeTestConnection(sessionId: "parent")
        conn.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        conn.sessionStore.upsert(makeTestSession(id: "child", workspaceId: "w1", status: .stopped))
        var streamConnects = 0
        conn._connectStreamForTesting = {
            streamConnects += 1
            return AsyncStream { _ in }
        }
        conn._getSessionRecordForTesting = { id in
            makeTestSession(id: id, workspaceId: "w1", name: "Child", status: .busy)
        }
        conn._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(
                dialogs: [
                    ExtensionUIRequest.DialogSnapshot(
                        id: "ask-live",
                        method: "ask",
                        questions: [
                            AskQuestion(
                                id: "q1",
                                question: "Answer me",
                                options: [],
                                multiSelect: false
                            ),
                        ],
                        allowCustom: true
                    ),
                ],
                serverNow: 1
            )
        }

        // The opener refreshes the record before it prepares the open.
        await conn.refreshSessionRecordIfPossible(sessionId: "child")
        await conn.prepareExternalSessionOpen(sessionId: "child")

        #expect(conn.focusedSessionId == "child")
        #expect(conn.sessionStore.session(id: "child")?.status == .busy)
        #expect(conn.focusedStreamBinder.streamURL?.path == "/workspaces/w1/sessions/child/stream")
        #expect(streamConnects == 1)
        #expect(ChatViewController.resolvedComposerAskRequest(
            conn.askRequestStore.pending(for: "child"),
            hasReviewComment: false
        )?.id == "ask-live")
        conn.disconnectStream()
    }

    @Test @MainActor func externalSessionOpenPrefetchesTimelineForChatViewCache() async throws {
        defer { TestURLProtocol.handler = nil }
        let sessionId = "child-trace"
        let (conn, _) = await makeTestConnection(sessionId: "parent", fingerprint: testTraceCacheServerId)
        conn.setAPIClientForTesting(makeTestURLProtocolClient(host: "localhost", scheme: "http"))
        conn.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        conn.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))
        conn._connectStreamForTesting = { AsyncStream { _ in } }
        conn._getSessionRecordForTesting = { id in
            makeTestSession(id: id, workspaceId: "w1", status: .busy)
        }
        conn._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(dialogs: [], serverNow: 1)
        }
        TestURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/\(sessionId)/trace-page")
            return try mockTracePageResponse(
                session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy),
                trace: [
                    TraceEvent(
                        id: "user-1",
                        type: .user,
                        timestamp: "2026-08-18T00:00:00Z",
                        text: "Stay in this session."
                    ),
                ],
                for: request
            )
        }

        await conn.refreshSessionRecordIfPossible(sessionId: sessionId)
        await conn.prepareExternalSessionOpen(sessionId: sessionId)

        let cached = await TimelineCache.shared.loadTrace(sessionId, serverId: testTraceCacheServerId)
        #expect(cached?.events.contains(where: { $0.text == "Stay in this session." }) == true)
        #expect(conn.focusedStreamBinder.streamURL?.path == "/workspaces/w1/sessions/\(sessionId)/stream")
        conn.disconnectStream()
        await TimelineCache.shared.removeTrace(sessionId, serverId: testTraceCacheServerId)
    }
}
