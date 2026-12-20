import Foundation
import Testing
@testable import Oppi

/// Cross-platform protocol contract tests.
///
/// Decodes canonical ServerMessage JSON maintained by the explicit updater
/// (`cd server && npm run protocol:fixtures:update`). If any message fails to
/// decode, the server and iOS are out of sync.
///
/// To regenerate the snapshot files explicitly:
///   cd server && npm run protocol:fixtures:update
@Suite("ProtocolSnapshot")
struct ProtocolSnapshotTests {

    @Test func withdrawalResultsKeepTakenInputSeparateFromQueueState() throws {
        let data = try ProtocolFixtures.data("server-messages.json")
        let fixture = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(fixture["messages"] as? [String: Any])
        for command in ["remove_queued_message", "take_queue"] {
            let value = (try #require(messages["command_result_\(command)"]))
            let encoded = try JSONSerialization.data(withJSONObject: value)
            let decoded = try JSONDecoder().decode(ServerMessage.self, from: encoded)
            guard case .commandResult(let name, _, let success, let result, _, _) = decoded else {
                Issue.record("Expected command result")
                continue
            }
            #expect(name == command)
            #expect(success)
            let queue = ServerMessageEffects.decodeQueueStateFromCommandData(result)
            #expect(queue != nil)
            if command == "take_queue" {
                #expect(queue?.steering.first?.attachments?.first?.id == "file-1")
                #expect(ServerMessageEffects.queueEffectsForCommandResult(command: command, success: success, data: result).applyQueueState == nil)
            }
        }
    }

    /// The server's refusal fixture names a code this app answers in its own words, with the
    /// action that resolves it; the runtime's text beside it is for the CLI and logs.
    @Test func aRefusedCommandCarriesTheCodeTheAppActsOn() throws {
        guard case .commandResult("prompt", _, false, _, let error, let code) = try decodeMessage("command_result_refused") else {
            Issue.record("Expected a failed prompt command result")
            return
        }
        #expect(error?.contains("/login") == true)
        let notice = try #require(TurnRefusalNotice(code: code))
        #expect(notice.action == .modelProviders)
        #expect(!notice.message.contains("/login"))
        // A failure without a code, or with one this build does not know, keeps the server's text.
        #expect(TurnRefusalNotice(code: nil) == nil)
        #expect(TurnRefusalNotice(code: "a_later_servers_code") == nil)
    }

    // MARK: - Snapshot Loading

    private func loadSnapshot() throws -> [String: Any] {
        let data = try ProtocolFixtures.data("server-messages.json")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return json["messages"] as? [String: Any] ?? [:]
    }

    /// Decode a single message from the snapshot by key.
    private func decodeMessage(_ key: String) throws -> ServerMessage {
        let messages = try loadSnapshot()
        guard let value = messages[key] else {
            throw NSError(domain: "ProtocolSnapshot", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No snapshot for key '\(key)'"
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(ServerMessage.self, from: data)
    }

    // MARK: - Decode Every Message Type

    @Test func displayFactsDecodeOnCallsUpdatesAndNestedRecords() throws {
        let start = try decodeMessage("tool_start_with_display")
        let update = try decodeMessage("tool_update_with_display")
        let end = try decodeMessage("tool_end_with_details")
        guard case .toolStart(let raw, _, _, _, _, let startDisplay, _, _) = start,
              case .toolUpdate(_, _, _, _, _, let updateDisplay, _, _) = update,
              case .toolEnd(_, _, _, _, _, let nested, _, _, _) = end else { Issue.record("Display fixtures"); return }
        #expect(raw == "mcp__coros__getActivityDetail")
        #expect(startDisplay == updateDisplay)
        #expect(startDisplay?.label(fallback: raw) == "coros · Get activity detail")
        #expect(startDisplay?.icon == "puzzlepiece")
        #expect(nested?.calls.first?.display == startDisplay)
    }

    /// The same `auth_renew_result` bytes reach the focused and dictation decoders as a server
    /// message and the app-event decoder as a stream frame, never as an app event.
    @Test func authRenewResultsDecodeOnEveryStream() throws {
        let renewed = StreamAuthRenewResult.renewed(expiresAt: Date(timeIntervalSince1970: 1_739_751_060))
        let refused = StreamAuthRenewResult.refused(reason: "wrong_device")
        #expect(try decodeMessage("auth_renew_result_renewed") == .authRenewResult(renewed))
        #expect(try decodeMessage("auth_renew_result_rejected") == .authRenewResult(refused))
        #expect(!renewed.isFinal && !refused.isFinal)

        let messages = try loadSnapshot()
        for (key, expected) in [("auth_renew_result_renewed", renewed), ("auth_renew_result_rejected", refused)] {
            let data = try JSONSerialization.data(withJSONObject: try #require(messages[key]))
            guard case .authRenewResult(let result) = try JSONDecoder().decode(AppEventStreamFrame.self, from: data) else {
                Issue.record("\(key) decoded as an app event")
                continue
            }
            #expect(result == expected)
        }
    }

    @Test func settingAuthoritySurvivesWireDecode() throws {
        guard case .toolEnd(_, _, _, _, _, _, let output, _, _) = try decodeMessage("tool_end_setting") else {
            Issue.record("Expected setting tool result"); return
        }
        #expect(output?.settingEffect == "voiceReplyMode")
    }

    @Test func decodeAllServerMessages() throws {
        let messages = try loadSnapshot()

        var failures: [String] = []

        for (key, value) in messages {
            let messageJSON = try JSONSerialization.data(withJSONObject: value)
            do {
                let decoded = try JSONDecoder().decode(ServerMessage.self, from: messageJSON)

                // Verify we didn't fall through to .unknown
                switch decoded {
                case .unknown(let type):
                    failures.append("\(key): decoded as .unknown(\(type))")
                default:
                    break
                }
            } catch {
                failures.append("\(key): \(error.localizedDescription)")
            }
        }

        #expect(failures.isEmpty, "Failed to decode \(failures.count) message(s):\n\(failures.joined(separator: "\n"))")
    }

    // MARK: - Specific Type Assertions

    @Test func orderedAssistantContentContract() throws {
        let messageEnd = try decodeMessage("message_end")
        guard case .messageEnd(_, let content, let assistantContent, let entryId, _, _) = messageEnd else {
            Issue.record("Expected structured message_end snapshot")
            return
        }
        #expect(entryId == "entry-assistant-1")
        #expect(content == "Before\n\nAfter")
        #expect(assistantContent?.map(\.kind) == ["text", "thinking", "text"])
        #expect(assistantContent?.map(\.contentIndex) == [0, 1, 2])
        #expect(assistantContent?.map(\.id) == [
            "entry-assistant-1-text-0",
            "entry-assistant-1-think-1",
            "entry-assistant-1-text-2",
        ])

        let agentMessage = try decodeMessage("message_end_agent")
        guard case .messageEnd(let role, let agentText, _, let agentEntryId, let origin, _) = agentMessage else {
            Issue.record("Expected an agent message_end snapshot")
            return
        }
        #expect(role == "user")
        #expect(agentText == "Verdict: correct.")
        #expect(agentEntryId == "42")
        #expect(origin == MessageOrigin(kind: "session", sessionId: "child-session-1", name: "Review", intent: "report"))

        let viewMessage = try decodeMessage("message_end_view")
        guard case .messageEnd(let viewRole, let viewText, _, let viewEntryId, let viewOrigin, _) = viewMessage else {
            Issue.record("Expected a view-origin message_end snapshot")
            return
        }
        #expect(viewRole == "user")
        #expect(viewText == "Looks good: w12/a3")
        #expect(viewEntryId == "44")
        #expect(viewOrigin == MessageOrigin(
            kind: "view",
            sessionId: "test-session-1",
            name: "Work",
            intent: "message",
            view: "acme.work"
        ))
        #expect(viewOrigin?.isView == true)

        let withContext = try decodeMessage("message_end_context")
        guard case .messageEnd("user", let typed, _, "43", nil, let context?) = withContext else {
            Issue.record("Expected a user message_end with context")
            return
        }
        #expect(typed == "Please fix these.")
        #expect(context.map(\.path) == ["Sources/App.swift", "docs/field-guide.pdf"])
        #expect(context[0].startLine == 12 && context[0].endLine == 14)
        #expect(context[1].startPage == 2 && context[1].endPage == 3)
        #expect(context.allSatisfy { $0.quote == nil })

        let textDelta = try decodeMessage("text_delta")
        guard case .textDelta(_, let deltaContentIndex) = textDelta else {
            Issue.record("Expected indexed text_delta snapshot")
            return
        }
        #expect(deltaContentIndex == 0)
    }

    @Test func connectedMessage() throws {
        let msg = try decodeMessage("connected")

        guard case .connected(let session) = msg else {
            Issue.record("Expected .connected, got \(msg.typeLabel)")
            return
        }

        #expect(session.id == "test-session-1")
        #expect(session.status == .ready)
        #expect(session.workspaceId == "ws-1")
        #expect(session.workspaceName == "My Workspace")
        #expect(session.name == "Test Session")
        #expect(session.model == "anthropic/claude-sonnet-4-20250514")
        #expect(session.messageCount == 5)
        #expect(session.tokens.input == 1500)
        #expect(session.tokens.output == 800)
        #expect(session.cost == 0.012)
        #expect(session.contextTokens == 2300)
        #expect(session.contextWindow == 200000)
        #expect(session.thinkingLevel == "high")
        #expect(session.launch?.agentId == "agent-reviewer")
        #expect(session.launch?.agentIcon == .symbol("checkmark.shield"))
        // Full Session records carry the launch parent under `launch`.
        #expect(session.parentSessionId == "parent-session-1")
    }

    @Test func sessionSummaryCarriesAgentPresentationSnapshot() throws {
        let msg = try decodeMessage("session_summary")
        guard case .sessionSummary(let summary) = msg else {
            Issue.record("Expected .sessionSummary")
            return
        }

        #expect(summary.agentId == "agent-reviewer")
        #expect(summary.agentIcon == .symbol("checkmark.shield"))
        #expect(summary.parentSessionId == "parent-session-1")
        #expect(summary.session.launch?.agentIcon == .symbol("checkmark.shield"))
    }

    /// A host-described mirror shows the host's name in place of the terminal glyph, and is
    /// read-only while its host is offline; a terminal Pi mirror keeps the glyph, its own words,
    /// and its composer.
    @Test func mirrorHostDecodesAndNamesTheMirrorMark() throws {
        guard case .sessionSummary(let summary) = try decodeMessage("session_summary_mirror_host") else {
            Issue.record("Expected .sessionSummary")
            return
        }
        var session = summary.session
        #expect(session.runtime == .piTui)
        #expect(session.mirror?.host == PiTuiMirrorHostInfo(
            id: "pi-roam", name: "Pi Roam", sessionUrl: "https://roam.example/s/1"
        ))
        let live = try #require(TerminalMirrorIndicatorPresentation(session: session))
        #expect(live.hostName == "Pi Roam")
        #expect(live.accessibilityLabel == "Pi Roam live")
        #expect(session.status != .stopped)
        #expect(session.offlineMirrorHost == nil)
        #expect(!session.isReadOnly)

        session.mirror?.status = "disconnected"
        #expect(TerminalMirrorIndicatorPresentation(session: session)?.accessibilityLabel == "Pi Roam offline")
        #expect(session.offlineMirrorHost?.name == "Pi Roam")
        #expect(session.isReadOnly)

        session.mirror?.host = nil
        let terminal = try #require(TerminalMirrorIndicatorPresentation(session: session))
        #expect(terminal.hostName == nil)
        #expect(terminal.accessibilityLabel == "pi-tui offline")
        #expect(session.offlineMirrorHost == nil)
        #expect(!session.isReadOnly)
    }

    @Test func engineDecodesFromFullSessionEnrollmentAndSummaryField() throws {
        func stateEngine(_ key: String) throws -> SessionEngine? {
            guard case .state(let session) = try decodeMessage(key) else { return nil }
            return session.engine
        }
        func summaryEngine(_ key: String) throws -> SessionEngine? {
            guard case .sessionSummary(let summary) = try decodeMessage(key) else { return nil }
            #expect(summary.session.engine == summary.engine)
            return summary.engine
        }
        // Full sessions mark durable with `serverDurable`; summaries with `engine`.
        #expect(try stateEngine("state_durable") == .durable)
        #expect(try stateEngine("state") == .classic)
        #expect(try summaryEngine("session_summary_durable") == .durable)
        #expect(try summaryEngine("session_summary") == .classic)
    }

    @Test func durableEngineSurvivesSessionEncodeRoundTrip() throws {
        guard case .state(let session) = try decodeMessage("state_durable") else {
            Issue.record("Expected .state")
            return
        }
        let reencoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(reencoded.engine == .durable)
        let classic = try JSONDecoder().decode(
            Session.self,
            from: JSONEncoder().encode(Session(
                id: "c", status: .ready, createdAt: Date(), lastActivity: Date(),
                messageCount: 0, tokens: TokenUsage(input: 0, output: 0), cost: 0
            ))
        )
        #expect(classic.engine == .classic)
    }

    @Test func parentServerMessagesPreserveIconFallbackAcrossEveryTaggedAndFutureCase() throws {
        let assetId = "ia_" + String(repeating: "A", count: 43)
        let cases: [(String, IconChoice)] = [
            ("state_icon_default", .defaultValue),
            ("state_icon_emoji", .emoji("🧘")),
            ("state_icon_genmoji", .genmoji(
                assetId: assetId,
                contentDescription: "A smiling fox"
            )),
            ("state_icon_image", .image(assetId: "ia_" + String(repeating: "B", count: 43))),
            ("state_icon_symbol_effect", .symbol("sparkles", effect: .bounce)),
            ("state_icon_malformed", .defaultValue),
            ("state_icon_future", .defaultValue),
            // An effect this build does not know keeps the symbol, still.
            ("state_icon_symbol_effect_future", .symbol("sparkles")),
        ]

        for (key, expected) in cases {
            let message = try decodeMessage(key)
            guard case .state(let session) = message else {
                Issue.record("Expected .state for \(key), got \(message.typeLabel)")
                continue
            }
            #expect(session.launch?.agentIcon == expected)
        }
    }

    @Test func programStatusDecodesOnFullSessionsAndSummaries() throws {
        guard case .state(let session) = try decodeMessage("state"),
              case .sessionSummary(let summary) = try decodeMessage("session_summary") else {
            Issue.record("Expected .state and .sessionSummary")
            return
        }
        let expected = ProgramStatus(
            state: .blocked,
            kind: .question,
            message: "Which database?",
            since: Date(timeIntervalSince1970: 1_739_750_455)
        )
        #expect(session.programStatus == expected)
        #expect(summary.programStatus == expected)
        #expect(summary.session.programStatus == expected)
        #expect(SessionSummary(from: session).programStatus == expected)

        let reencoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(reencoded.programStatus == expected)
    }

    /// A session that stopped on an error keeps its reason on the wire, and lists in Your Turn as an error.
    @Test func aStoppedErrorDecodesWithItsReasonAndListsInYourTurn() throws {
        guard case .state(let session) = try decodeMessage("state_stopped_error") else {
            Issue.record("Expected .state")
            return
        }
        let reason = "429 Resource exhausted: quota exceeded for this model"
        #expect(session.status == .stopped)
        #expect(session.programStatus == ProgramStatus(
            state: .error,
            message: reason,
            since: Date(timeIntervalSince1970: 1_739_750_455)
        ))
        #expect(session.stoppedErrorReason == reason)
        #expect(SessionListPresentation.classify(session) == SessionListClassification(section: .yourTurn, status: .error, stoppedOnError: true))
        #expect(SessionSummary(from: session).session.stoppedErrorReason == reason)
    }

    @Test func unknownProgramStatusValuesKeepTheRowAndTheirRawValue() throws {
        guard case .state(let session) = try decodeMessage("state_program_status_future"),
              case .sessionSummary(let summary) = try decodeMessage(
                "session_summary_program_status_future"
              ) else {
            Issue.record("Expected .state and .sessionSummary")
            return
        }
        #expect(session.id == "test-session-1")
        #expect(session.programStatus?.state == .unknown("paused"))
        #expect(session.programStatus?.kind == .unknown("mystery"))
        #expect(summary.programStatus?.state == .unknown("paused"))
        #expect(summary.programStatus?.message == "Later")

        let reencoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(reencoded.programStatus?.state.rawValue == "paused")
        #expect(reencoded.programStatus?.kind?.rawValue == "mystery")
    }

    @Test func unknownLifecycleStatusKeepsTheSessionAsAnIdleRow() throws {
        guard case .state(let session) = try decodeMessage("state_status_future"),
              case .sessionSummary(let summary) = try decodeMessage("session_summary_status_future") else {
            Issue.record("Expected .state and .sessionSummary")
            return
        }
        #expect(session.id == "test-session-1")
        #expect(session.status == .unknown)
        #expect(summary.status == .unknown)
        #expect(!session.status.isRunning)
        #expect(SessionListPresentation.activeSectionKind(for: session) == .yourTurn)
    }

    @Test func everyKnownProgramStatusValueRoundTripsToItsCase() throws {
        let states: [(String, ProgramStatusState)] = [
            ("idle", .idle), ("working", .working), ("done", .done),
            ("blocked", .blocked), ("error", .error),
        ]
        for (raw, state) in states {
            let status = try JSONDecoder().decode(
                ProgramStatus.self,
                from: Data(#"{"state":"\#(raw)","since":1000}"#.utf8)
            )
            #expect(status.state == state)
            #expect(status.kind == nil)
            #expect(status.message == nil)
            #expect(status.since == Date(timeIntervalSince1970: 1))
        }
        let kinds: [(String, ProgramStatusKind)] = [
            ("permission", .permission), ("question", .question), ("auth", .auth),
        ]
        for (raw, kind) in kinds {
            let status = try JSONDecoder().decode(
                ProgramStatus.self,
                from: Data(#"{"state":"blocked","kind":"\#(raw)","since":1}"#.utf8)
            )
            #expect(status.kind == kind)
        }
    }

    @Test func malformedProgramStatusDropsOnlyThatFieldNotTheSession() throws {
        func decodeSession(programStatus: String?) throws -> Session {
            let extra = programStatus.map { #","programStatus":\#($0)"# } ?? ""
            let json = #"""
            {"id":"s","status":"ready","createdAt":1,"lastActivity":2,"messageCount":0,
             "tokens":{"input":0,"output":0},"cost":0\#(extra)}
            """#
            return try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }
        #expect(try decodeSession(programStatus: nil).programStatus == nil)
        for malformed in [
            #"{"state":7,"since":1}"#,
            #"{"state":"done"}"#,
            #"{"state":"done","since":"later"}"#,
            #""working""#,
        ] {
            let session = try decodeSession(programStatus: malformed)
            #expect(session.id == "s", "\(malformed)")
            #expect(session.programStatus == nil, "\(malformed)")
        }
        // A kind that is not a string loses the kind, not the status.
        let status = try decodeSession(
            programStatus: #"{"state":"blocked","kind":3,"since":1}"#
        ).programStatus
        #expect(status?.state == .blocked)
        #expect(status?.kind == nil)
    }

    @Test func sessionChangeStats() throws {
        let msg = try decodeMessage("connected")

        guard case .connected(let session) = msg else {
            Issue.record("Expected .connected")
            return
        }

        let stats = session.changeStats
        #expect(stats != nil)
        #expect(stats?.mutatingToolCalls == 3)
        #expect(stats?.filesChanged == 6)
        #expect(stats?.changedFiles == ["src/main.ts", "README.md"])
        #expect(stats?.changedFilesOverflow == 4)
    }

    @Test func extensionUIRequest() throws {
        let msg = try decodeMessage("extension_ui_request")

        guard case .extensionUIRequest(let req) = msg else {
            Issue.record("Expected .extensionUIRequest, got \(msg.typeLabel)")
            return
        }

        #expect(req.id == "ui-001")
        #expect(req.sessionId == "test-session-1")
        #expect(req.method == "select")
        #expect(req.title == "Choose a model")
        #expect(req.options == ["claude-sonnet", "claude-opus"])
        #expect(req.extensionScopeId == "npm:review-helper")
        #expect(req.extensionDisplayName == "Review Helper")
    }

    @Test func extensionUINotification() throws {
        let msg = try decodeMessage("extension_ui_notification")

        guard case .extensionUINotification(let notification) = msg else {
            Issue.record("Expected .extensionUINotification, got \(msg.typeLabel)")
            return
        }

        #expect(notification.method == "setWidget")
        #expect(notification.widgetKey == "review")
        #expect(notification.extensionScopeId == "npm:review-helper")
        #expect(notification.extensionDisplayName == "Review Helper")

        // A section's activity row carries its progress and the time its state began.
        guard case .section(_, let title, _, let blocks)? = notification.nativeSurface?.blocks.first,
              case .activityList(_, let rows)? = blocks.first,
              let row = rows.first else {
            Issue.record("Expected a section holding an activity list")
            return
        }
        #expect(title == "Running")
        #expect(row.since == 1_762_800_000_000)
        #expect(row.progress == 0.4)
        #expect(row.state == "running")
    }

    @Test func extensionUISettled() throws {
        let msg = try decodeMessage("extension_ui_settled")

        guard case .extensionUISettled(let id, let sessionId) = msg else {
            Issue.record("Expected .extensionUISettled, got \(msg.typeLabel)")
            return
        }

        #expect(id == "ui-001")
        #expect(sessionId == "test-session-1")
    }

    @Test func turnAck() throws {
        let msg = try decodeMessage("turn_ack")

        guard case .turnAck(let command, let clientTurnId, let stage, let requestId, let duplicate) = msg else {
            Issue.record("Expected .turnAck, got \(msg.typeLabel)")
            return
        }

        #expect(command == "prompt")
        #expect(clientTurnId == "turn-abc-123")
        #expect(stage == .accepted)
        #expect(requestId == "req-001")
        #expect(duplicate == false)
    }

    @Test func toolExecution() throws {
        // tool_start
        let startMsg = try decodeMessage("tool_start")
        guard case .toolStart(let tool, _, let toolCallId, _, _, _, _, _) = startMsg else {
            Issue.record("Expected .toolStart")
            return
        }
        #expect(tool == "bash")
        #expect(toolCallId == "tc-001")

        // tool_update
        let updateMsg = try decodeMessage("tool_update")
        guard case .toolUpdate(let updateTool, _, let updateToolCallId, _, _, _, _, _) = updateMsg else {
            Issue.record("Expected .toolUpdate")
            return
        }
        #expect(updateTool == "write")
        #expect(updateToolCallId == "tc-update-001")

        // tool_output
        let outputMsg = try decodeMessage("tool_output")
        guard case .toolOutput(let output, let isError, _, _, _, _, _, _, _) = outputMsg else {
            Issue.record("Expected .toolOutput")
            return
        }
        #expect(output == "All 42 tests passed")
        #expect(isError == false)

        // tool_end
        let endMsg = try decodeMessage("tool_end")
        guard case .toolEnd(let endTool, _, _, _, _, _, _, _, _) = endMsg else {
            Issue.record("Expected .toolEnd")
            return
        }
        #expect(endTool == "bash")

        // tool_end_with_details
        let detailsMsg = try decodeMessage("tool_end_with_details")
        guard case .toolEnd(let detTool, _, let details, let isError, let resultSegs, _, _, _, _) = detailsMsg else {
            Issue.record("Expected .toolEnd with details")
            return
        }
        #expect(detTool == "remember")
        #expect(isError == false)
        if case .object(let dict) = details {
            #expect(dict["file"] == .string("2026-02-18.md"))
            #expect(dict["redacted"] == .bool(false))
        } else {
            Issue.record("Expected object details")
        }
        // Result segments from server mobile renderer
        #expect(resultSegs != nil)
        #expect(resultSegs?.count == 2)
        #expect(resultSegs?[0].text == "✓ Saved")
        #expect(resultSegs?[0].style == .success)
        #expect(resultSegs?[1].style == .muted)

        // tool_start_with_segments
        let segMsg = try decodeMessage("tool_start_with_segments")
        guard case .toolStart(let segTool, let segArgs, _, let callSegs, _, _, _, _) = segMsg else {
            Issue.record("Expected .toolStart with callSegments")
            return
        }
        #expect(segTool == "read")
        #expect(segArgs["path"] == .string("src/main.ts"))
        #expect(callSegs != nil)
        #expect(callSegs?.count == 3)
        #expect(callSegs?[0].text == "read ")
        #expect(callSegs?[0].style == .bold)
        #expect(callSegs?[1].text == "src/main.ts")
        #expect(callSegs?[1].style == .accent)
        #expect(callSegs?[2].text == ":1-50")
        #expect(callSegs?[2].style == .warning)
    }

    @Test func cacheMiss() throws {
        let msg = try decodeMessage("cache_miss")
        guard case .cacheMiss(let id, let message) = msg else {
            Issue.record("Expected .cacheMiss")
            return
        }
        #expect(id == "cache-miss:1739750460000:anthropic/claude-sonnet-4-20250514")
        #expect(message == "Cache miss after 5m idle: 69k tokens re-billed (~$0.79)")
    }

    @Test func notice() throws {
        let msg = try decodeMessage("notice")
        guard case .notice(let id, let message) = msg else {
            Issue.record("Expected .notice")
            return
        }
        #expect(id == "worktree-rebind:test-session-1")
        #expect(message == "Resuming on Main checkout. The worktree is gone.")
    }

    @Test func compaction() throws {
        let startMsg = try decodeMessage("compaction_start")
        guard case .compactionStart(let reason) = startMsg else {
            Issue.record("Expected .compactionStart")
            return
        }
        #expect(reason == "Context window 85% full")

        let endMsg = try decodeMessage("compaction_end")
        guard case .compactionEnd(let aborted, let willRetry, let summary, let tokensBefore, let errorMessage) = endMsg else {
            Issue.record("Expected .compactionEnd")
            return
        }
        #expect(aborted == false)
        #expect(willRetry == false)
        #expect(summary == "Compacted 15k tokens to 8k tokens")
        #expect(tokensBefore == 15000)
        #expect(errorMessage == nil)

        let failedMsg = try decodeMessage("compaction_end_error")
        guard case .compactionEnd(_, _, _, _, let failedError) = failedMsg else {
            Issue.record("Expected .compactionEnd for compaction_end_error")
            return
        }
        #expect(failedError == "provider overloaded")
    }

    @Test func retry() throws {
        let startMsg = try decodeMessage("retry_start")
        guard case .retryStart(let attempt, let maxAttempts, let delayMs, let errorMessage) = startMsg else {
            Issue.record("Expected .retryStart")
            return
        }
        #expect(attempt == 1)
        #expect(maxAttempts == 3)
        #expect(delayMs == 5000)
        #expect(errorMessage == "API overloaded")

        let endMsg = try decodeMessage("retry_end")
        guard case .retryEnd(let success, let endAttempt, _) = endMsg else {
            Issue.record("Expected .retryEnd")
            return
        }
        #expect(success == true)
        #expect(endAttempt == 2)
    }

    @Test func stopLifecycle() throws {
        let reqMsg = try decodeMessage("stop_requested")
        guard case .stopRequested(let source, _) = reqMsg else {
            Issue.record("Expected .stopRequested")
            return
        }
        #expect(source == .user)

        let confMsg = try decodeMessage("stop_confirmed")
        guard case .stopConfirmed = confMsg else {
            Issue.record("Expected .stopConfirmed")
            return
        }

        let failMsg = try decodeMessage("stop_failed")
        guard case .stopFailed(let failSource, let reason) = failMsg else {
            Issue.record("Expected .stopFailed")
            return
        }
        #expect(failSource == .timeout)
        #expect(reason.contains("SIGTERM"))
    }

    @Test func errorMessage() throws {
        let msg = try decodeMessage("error")

        guard case .error(let message, let code, let fatal) = msg else {
            Issue.record("Expected .error")
            return
        }
        #expect(message == "Model API rate limit exceeded")
        #expect(code == "rate_limit")
        #expect(fatal == false)
    }

}
