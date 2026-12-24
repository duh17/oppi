import Foundation
import os
import Testing
@testable import Oppi

/// A send carries this device's permissions; the server's refusal asks and the same send goes
/// again (`AISharingGate`).
@Suite("AI sharing on each send")
@MainActor
struct AISharingSendTests {
    private static let moved = AISharingRequired(
        provider: "lab", feature: nil, target: nil, host: "b.example.com",
        destination: .init(kind: "cloud", name: "Lab")
    )

    /// A sender on `connection` that answers each question with `answers`, in order.
    @MainActor
    private final class Asking {
        var asked: [AISharingConsent.Recipient] = []
        private var answers: [Bool]

        init(_ answers: [Bool]) { self.answers = answers }

        func gate() -> AISharingGate {
            AISharingGate(serverId: "sha256:asking") { [self] recipient in
                asked.append(recipient)
                return answers.isEmpty ? false : answers.removeFirst()
            }
        }
    }

    struct Refusal: CustomTestStringConvertible {
        let testDescription: String
        /// How many times the server refuses the turn, and what the person answers.
        let refusals: Int
        let answers: [Bool]
        let sends: Int
        let arrives: Bool
    }

    @Test(arguments: [
        Refusal(testDescription: "an older server, or an allowed address", refusals: 0, answers: [], sends: 1, arrives: true),
        Refusal(testDescription: "Allow", refusals: 1, answers: [true], sends: 2, arrives: true),
        Refusal(testDescription: "Not Now", refusals: 1, answers: [false], sends: 1, arrives: false),
        Refusal(testDescription: "a server that refuses what was just allowed", refusals: 9, answers: [true, true, true], sends: 2, arrives: false),
    ])
    func aRefusedTurnAsksAndGoesAgainAsTheSameTurn(_ refusal: Refusal) async throws {
        let connection = ServerConnection()
        connection._setActiveSessionIdForTesting("s1")
        let asking = Asking(refusal.answers)
        connection.sender.aiSharing = asking.gate()
        var turns: [String?] = []
        var requests: Set<String?> = []
        connection._sendMessageForTesting = { [weak connection] message in
            guard case .prompt(_, _, _, _, let requestId, let turnId) = message else { return }
            turns.append(turnId)
            requests.insert(requestId)
            let reply: ServerMessage = turns.count <= refusal.refusals
                ? .sharingRequired(command: "prompt", requestId: requestId, required: Self.moved)
                : .commandResult(command: "prompt", requestId: requestId, success: true, data: nil, error: nil)
            connection?.routeStreamMessage(StreamFrameEvent(sessionId: "s1", message: reply, meta: nil))
        }

        if refusal.arrives {
            try await connection.sendPrompt("hello", clientTurnId: "turn-1")
        } else {
            await #expect(throws: AISharingRequiredError(required: Self.moved, afterAllow: refusal.sends > 1)) {
                try await connection.sendPrompt("hello", clientTurnId: "turn-1")
            }
        }
        #expect(turns == Array(repeating: "turn-1", count: refusal.sends))
        #expect(requests.count == refusal.sends, "a late refusal of the first send must not reach the second")
        #expect(asking.asked.count == min(refusal.refusals, 1))
        #expect(asking.asked.allSatisfy { $0.name == "Lab" && $0.hosts == ["b.example.com"] })
    }

    /// Nothing waits for an answer to an extension, so the refusal alone brings it back.
    @Test(arguments: [true, false])
    func aRefusedExtensionAnswerGoesAgainOnlyAfterAYes(allows: Bool) async throws {
        let connection = ServerConnection()
        connection._setActiveSessionIdForTesting("s1")
        let asking = Asking([allows])
        connection.sender.aiSharing = asking.gate()
        var values: [String?] = []
        var requestId: String?
        connection._sendMessageForTesting = { message in
            guard case .extensionUIResponse(_, let value, _, _, let id) = message else { return }
            values.append(value)
            requestId = id
        }
        try await connection.sender.dispatchSend(
            .extensionUIResponse(id: "q1", value: "the release branch", requestId: "r1"), sessionIdOverride: "s1"
        )
        connection.routeStreamMessage(StreamFrameEvent(
            sessionId: "s1",
            message: .sharingRequired(command: "extension_ui_response", requestId: requestId, required: Self.moved),
            meta: nil
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { asking.asked.count == 1 })
        if allows {
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) { values.count == 2 })
            #expect(values.last == "the release branch")
        } else {
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { values.count == 1 })
        }
    }

    /// The question is answered at once for what is already allowed, so a server that keeps
    /// refusing would be sent the same thing without end.
    @Test func aServerThatKeepsRefusingWhatWasAllowedGetsItTwiceAtMost() async throws {
        let connection = ServerConnection()
        connection._setActiveSessionIdForTesting("s1")
        let asking = Asking([true, true, true])
        connection.sender.aiSharing = asking.gate()
        var answers = 0
        connection._sendMessageForTesting = { [weak connection] message in
            guard case .extensionUIResponse(_, _, _, _, let requestId) = message else { return }
            answers += 1
            connection?.routeStreamMessage(StreamFrameEvent(
                sessionId: "s1",
                message: .sharingRequired(command: "extension_ui_response", requestId: requestId, required: Self.moved),
                meta: nil
            ))
        }
        try await connection.sender.dispatchSend(
            .extensionUIResponse(id: "q1", value: "the release branch", requestId: "r1"), sessionIdOverride: "s1"
        )

        let service = AISharingRequired(
            provider: nil, feature: "dictation", target: "https://asr.example.com", host: "asr.example.com", destination: nil
        )
        let dictation = Asking([true, true, true])
        let socket = TestDictationSocket()
        let messages = AsyncStream<ServerMessage>.makeStream()
        socket.onSendDictation = { message in
            guard case .dictationStart = message else { return }
            messages.continuation.yield(.sharingRequired(command: "dictation_start", requestId: nil, required: service))
        }
        let take = OppiDictationStreamTransport(
            socket: socket, messages: messages.stream, contextualStrings: [], aiSharing: dictation.gate()
        )
        await #expect(throws: AISharingRequiredError(required: service)) {
            _ = try await take.start(vocabulary: [], language: nil)
        }
        #expect(dictation.asked.count == 1)
        #expect(socket.sentMessages.count { if case .dictationStart = $0 { true } else { false } } == 2)

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { answers == 2 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { answers == 2 })
        #expect(asking.asked.count == 1)
    }

    @Test func onlyWhatGivesAnAIServiceWordsOrVoiceCarriesThePermissions() throws {
        let sharing = AISharing(providers: [.init(id: "lab", hosts: ["a.example.com"])], dictation: nil, liveVoice: ["xAI"])
        func sent(_ message: ClientMessage, _ sharing: AISharing?) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: message.jsonData(sharing: sharing)) as? [String: Any])
        }
        let carriers: [ClientMessage] = [
            .prompt(message: "hi", clientTurnId: "t"), .setModel(provider: "lab", modelId: "m"), .compact(), .navigateTree(targetId: "1", summarize: true),
            .runCardAction(entry: 1, action: "a"), .extensionUIResponse(id: "q", value: "x"),
            .voiceCallStart(clientCallId: "c"), .voiceCallKeepAlive(callId: "c", controllerLeaseEpoch: 1), .dictationStart(),
        ]
        for message in carriers {
            let field = try #require(try sent(message, sharing)["sharing"] as? [String: Any], "\(message.typeLabel)")
            #expect((field["providers"] as? [[String: Any]])?.first?["hosts"] as? [String] == ["a.example.com"])
            #expect(field["liveVoice"] as? [String] == ["xAI"])
            #expect(throws: AISharingMissingError.self, "\(message.typeLabel) would pass as an older app's") {
                _ = try sent(message, nil)
            }
        }
        let others: [ClientMessage] = [
            .navigateTree(targetId: "1", summarize: false), .extensionUIResponse(id: "q", cancelled: true),
            .extensionUIResponse(id: "q", confirmed: true),
            .stop(), .getQueue(),
        ]
        for message in others { #expect(try sent(message, sharing)["sharing"] == nil, "\(message.typeLabel)") }
    }

    /// Quick Session's Agent launch and a chat without its stream send over HTTP.
    @Test(arguments: [true, false])
    func aRefusedCommandOverHTTPAsksAndGoesAgain(allows: Bool) async throws {
        let sends = OSAllocatedUnfairLock(initialState: 0)
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path.hasSuffix("/command") == true else { return nil }
            let count = sends.withLock { count in
                count += 1
                return count
            }
            let refused = #"{"messages":[{"type":"command_result","command":"prompt","requestId":"r","success":false,"error":"no","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab","host":"b.example.com","destination":{"kind":"cloud","name":"Lab"}}}]}"#
            let done = #"{"messages":[{"type":"command_result","command":"prompt","requestId":"r","success":true}]}"#
            return try mockJSONResponse(json: count == 1 ? refused : done, for: request)
        })
        defer { routes.end() }
        let api = makeTestURLProtocolClient(host: "consent-http.test")
        let asking = Asking([allows])
        api.aiSharing = asking.gate()

        let send = { @MainActor in
            try await api.sendSessionCommand(
                scope: .workspace("w1"), sessionId: "s1",
                message: .prompt(message: "hello", requestId: "r", clientTurnId: "turn-1")
            )
        }
        if allows {
            try await send()
        } else {
            await #expect(throws: AISharingRequiredError(required: Self.moved)) { try await send() }
        }
        #expect(asking.asked.count == 1)
        #expect(sends.withLock { $0 } == (allows ? 2 : 1))
        _ = await routes.settle()
    }
}
