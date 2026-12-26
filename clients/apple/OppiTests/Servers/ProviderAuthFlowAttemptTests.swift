import Foundation
import Testing
@testable import Oppi

// MARK: - Provider sign-in attempt

private func flowSnapshot(
    id: String = "pa_1",
    status: ProviderAuthFlowSnapshot.Status,
    updatedAt: Double,
    prompt: ProviderAuthFlowSnapshot.Prompt? = nil
) -> ProviderAuthFlowSnapshot {
    ProviderAuthFlowSnapshot(
        flowId: id,
        providerId: "openai-codex",
        flowType: .oauth,
        launchMode: .phoneBrowser,
        status: status,
        auth: nil,
        prompt: prompt,
        lastProgress: nil,
        error: nil,
        createdAt: 0,
        updatedAt: updatedAt,
        expiresAt: 600_000
    )
}

/// Scripted server for one flow. Each poll suspends until the test answers it.
private actor ScriptedProviderAuthClient: ProviderAuthFlowClient {
    enum Call: Equatable {
        case get(String)
        case answer(String, to: String?)
        case manualCode(String, String)
        case cancel(String)
    }

    private(set) var calls: [Call] = []
    private var pendingGets: [CheckedContinuation<ProviderAuthFlowSnapshot, Error>] = []
    private var holdsAnswers = true
    private var pendingAnswers: [CheckedContinuation<ProviderAuthFlowSnapshot, Error>] = []
    private let cancelResult: Result<ProviderAuthFlowSnapshot, Error>

    init(cancelResult: Result<ProviderAuthFlowSnapshot, Error>) {
        self.cancelResult = cancelResult
    }

    var pendingGetCount: Int { pendingGets.count }
    var pendingAnswerCount: Int { pendingAnswers.count }

    /// Answers the one sent; a later one fails at once, so a test that sends one too many ends.
    func reply(with result: Result<ProviderAuthFlowSnapshot, Error>) {
        holdsAnswers = false
        pendingAnswers.removeFirst().resume(with: result)
    }

    func answerGet(_ index: Int, with result: Result<ProviderAuthFlowSnapshot, Error>) {
        pendingGets.remove(at: index).resume(with: result)
    }

    func getProviderAuthFlow(flowId: String) async throws -> ProviderAuthFlowSnapshot {
        calls.append(.get(flowId))
        return try await withCheckedThrowingContinuation { pendingGets.append($0) }
    }

    func submitProviderAuthPromptResponse(flowId: String, value: String, question: String?) async throws -> ProviderAuthFlowSnapshot {
        calls.append(.answer(value, to: question))
        guard holdsAnswers else { throw URLError(.networkConnectionLost) }
        return try await withCheckedThrowingContinuation { pendingAnswers.append($0) }
    }

    func submitProviderAuthManualCode(flowId: String, input: String, question: String?) async throws -> ProviderAuthFlowSnapshot {
        calls.append(.manualCode(flowId, input))
        return flowSnapshot(id: flowId, status: .awaitingExternal, updatedAt: 5)
    }

    func cancelProviderAuthFlow(flowId: String, reason: String?) async throws -> ProviderAuthFlowSnapshot {
        calls.append(.cancel(flowId))
        return try cancelResult.get()
    }
}

@MainActor
private func eventually(_ condition: () async -> Bool) async throws {
    for _ in 0..<2_000 {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("Condition was not met")
    throw CancellationError()
}

@MainActor
@Suite("Provider sign-in attempt")
struct ProviderAuthFlowAttemptTests {
    private func makeAttempt(
        client: ScriptedProviderAuthClient,
        flow: ProviderAuthFlowSnapshot = flowSnapshot(status: .awaitingManualCode, updatedAt: 1),
        sleep: @escaping ProviderAuthFlowAttempt.Sleep = { _ in try await Task.sleep(for: .seconds(3_600)) }
    ) -> ProviderAuthFlowAttempt {
        ProviderAuthFlowAttempt(
            flow: flow,
            client: client,
            serverId: "server-a",
            serverName: "Studio",
            providerName: "ChatGPT (Codex)",
            sleep: sleep
        )
    }

    @Test func pastedCodeAndCancelGoToTheServerThatStartedTheFlow() async throws {
        let starter = ScriptedProviderAuthClient(
            cancelResult: .success(flowSnapshot(status: .cancelled, updatedAt: 9))
        )
        let attempt = makeAttempt(client: starter)

        attempt.input = "  pasted-code "
        await attempt.submitManualCode()
        #expect(await attempt.cancel(reason: "Cancelled by user"))

        #expect(await starter.calls == [.manualCode("pa_1", "pasted-code"), .cancel("pa_1")])
        #expect(attempt.flow.status == .cancelled)
        #expect(attempt.isSettled)
    }

    // MARK: What is typed is for one question

    private static func asks(_ id: String, _ message: String, secret: Bool = false, updatedAt: Double) -> ProviderAuthFlowSnapshot {
        flowSnapshot(
            status: .awaitingPrompt, updatedAt: updatedAt,
            prompt: .init(message: message, placeholder: nil, allowEmpty: true, options: nil, id: id, secret: secret)
        )
    }
    private static let key = "a made-up key"
    private static let asksForKey = asks("q-1", "Key", secret: true, updatedAt: 1)
    private static let asksForAccount = asks("q-2", "Account", updatedAt: 2)

    /// The server has the key, its reply is lost, and the next question is one everybody can read.
    @Test func aKeyWhoseReplyIsLostNeverStandsInTheNextQuestionsField() async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client, flow: Self.asksForKey, sleep: { _ in })
        let forKey = try #require(attempt.question)
        attempt.type(Self.key, for: forKey)
        #expect(attempt.input == Self.key)
        let sent = Task { await attempt.submitPromptResponse(attempt.input, for: forKey) }
        try await eventually { await client.pendingAnswerCount == 1 }
        await client.reply(with: .failure(URLError(.networkConnectionLost)))
        await sent.value
        #expect(attempt.input == Self.key, "it can be sent again to the same question")
        #expect(attempt.actionError != nil)

        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        await client.answerGet(0, with: .success(Self.asksForAccount))
        try await eventually { attempt.flow.prompt?.id == "q-2" }
        attempt.stopPolling()
        #expect(attempt.input.isEmpty)
        #expect(attempt.actionError == nil, "the answer did arrive")

        // What the key's field still says, or a tap from before, is no answer to this one.
        attempt.type(Self.key, for: forKey)
        #expect(attempt.input.isEmpty)
        await attempt.submitPromptResponse(Self.key, for: forKey)
        #expect(await client.calls.filter { $0 != .get("pa_1") } == [.answer(Self.key, to: "q-1")])
    }

    /// A poll brings the next question while the answer to the first is still out, whatever becomes of that.
    @Test(arguments: [true, false])
    func anAnswersReplyLeavesTheNextQuestionsTextAlone(arrives: Bool) async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client, flow: Self.asksForKey)
        let forKey = try #require(attempt.question)
        attempt.type(Self.key, for: forKey)
        let sent = Task { await attempt.submitPromptResponse(Self.key, for: forKey) }
        try await eventually { await client.pendingAnswerCount == 1 }
        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        await client.answerGet(0, with: .success(Self.asksForAccount))
        try await eventually { attempt.flow.prompt?.id == "q-2" }
        attempt.stopPolling()
        #expect(attempt.input.isEmpty)
        attempt.type("acorn", for: attempt.question)
        await client.reply(with: arrives ? .success(Self.asksForAccount) : .failure(URLError(.timedOut)))
        await sent.value
        #expect(attempt.input == "acorn")
        #expect(attempt.actionError == nil)
    }

    @Test(arguments: [ProviderAuthFlowSnapshot.Status.completed, .failed, .cancelled, .expired, nil])
    func whatIsTypedEndsWithTheSignIn(as end: ProviderAuthFlowSnapshot.Status?) async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client, flow: Self.asksForKey)
        attempt.type(Self.key, for: attempt.question)
        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        await client.answerGet(0, with: end.map { .success(flowSnapshot(status: $0, updatedAt: 2)) }
            ?? .failure(APIError.server(status: 404, message: "Flow not found")))
        try await eventually { attempt.isSettled }
        #expect(attempt.input.isEmpty)
        #expect(attempt.question == nil)
        attempt.type(Self.key, for: attempt.question)
        #expect(attempt.input.isEmpty, "nothing is asked any more")
    }

    @Test func cancelingForgetsWhatIsTyped() async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .success(flowSnapshot(status: .cancelled, updatedAt: 9)))
        let attempt = makeAttempt(client: client, flow: Self.asksForKey)
        attempt.type(Self.key, for: attempt.question)
        #expect(await attempt.cancel(reason: "Cancelled by user"))
        #expect(attempt.input.isEmpty)
    }

    /// The browser can be back before the server asks for its code.
    @Test(arguments: [true, false])
    func anEarlyCallbackWaitsForTheCodeAlone(isCode: Bool) async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client, flow: flowSnapshot(status: .awaitingExternal, updatedAt: 1))
        attempt.input = "orchard://back"
        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        await client.answerGet(0, with: .success(isCode ? flowSnapshot(status: .awaitingManualCode, updatedAt: 2) : Self.asksForAccount))
        try await eventually { attempt.question != nil }
        attempt.stopPolling()
        #expect(attempt.input == (isCode ? "orchard://back" : ""))
    }

    @Test func dismissingALiveSheetKeepsTheLoginAndPolling() async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client)
        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }

        #expect(attempt.sheetDismissed())
        #expect(attempt.isPolling)
        #expect(await client.calls == [.get("pa_1")])

        await client.answerGet(0, with: .success(flowSnapshot(status: .completed, updatedAt: 2)))
        try await eventually { !attempt.isPolling }
        #expect(attempt.flow.status == .completed)
        #expect(!attempt.sheetDismissed())
    }

    @Test func failedCancelKeepsTheAttemptLiveWithTheError() async throws {
        let client = ScriptedProviderAuthClient(
            cancelResult: .failure(APIError.server(status: 503, message: "Server busy"))
        )
        let attempt = makeAttempt(client: client)

        #expect(await attempt.cancel(reason: "Cancelled by user") == false)
        #expect(!attempt.isSettled)
        #expect(attempt.actionError?.contains("Server busy") == true)
    }

    @Test func latePollFromAReplacedTaskIsIgnoredAndKeepsTheNewerPoll() async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client)

        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        // App became active again: polling restarts for the same flow.
        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 2 }

        await client.answerGet(1, with: .success(flowSnapshot(status: .awaitingExternal, updatedAt: 3)))
        try await eventually { attempt.flow.status == .awaitingExternal }

        // The replaced request answers last, with a newer terminal state.
        await client.answerGet(0, with: .success(flowSnapshot(status: .completed, updatedAt: 4)))
        for _ in 0..<50 { await Task.yield() }

        #expect(attempt.flow.status == .awaitingExternal)
        #expect(attempt.isPolling)
        attempt.stopPolling()
    }

    @Test func pollingRetriesTransientErrorsAndStopsWhenTheFlowIsGone() async throws {
        let client = ScriptedProviderAuthClient(cancelResult: .failure(APIError.invalidResponse))
        let attempt = makeAttempt(client: client, sleep: { _ in })

        attempt.startPolling()
        try await eventually { await client.pendingGetCount == 1 }
        await client.answerGet(0, with: .failure(URLError(.networkConnectionLost)))
        try await eventually { await client.pendingGetCount == 1 }
        #expect(attempt.refreshError != nil)
        #expect(!attempt.isSettled)

        await client.answerGet(0, with: .failure(APIError.server(status: 404, message: "Flow not found")))
        try await eventually { !attempt.isPolling }
        #expect(attempt.isGone)
        #expect(await attempt.cancel(reason: "Cancelled by user"))
        #expect(await client.calls == [.get("pa_1"), .get("pa_1")])
    }

    @Test func retryDelayBacksOffAndIsBounded() {
        let first = ProviderAuthFlowAttempt.retryDelay(afterFailures: 1)
        #expect(first > ProviderAuthFlowAttempt.pollInterval)
        #expect(ProviderAuthFlowAttempt.retryDelay(afterFailures: 2) > first)
        #expect(ProviderAuthFlowAttempt.retryDelay(afterFailures: 50) == ProviderAuthFlowAttempt.maxRetryDelay)
        #expect(ProviderAuthFlowAttempt.retryDelay(afterFailures: Int.max) == ProviderAuthFlowAttempt.maxRetryDelay)
    }

    @Test func onlyHTTPSOrLoopbackHTTPSignInLinksAreOpenable() {
        #expect(ProviderAuthFlowPresentation.signInURL("https://auth.openai.com/authorize") != nil)
        #expect(ProviderAuthFlowPresentation.signInURL("http://localhost:1455/cb") != nil)
        #expect(ProviderAuthFlowPresentation.signInURL("http://127.0.0.1:1455/cb") != nil)
        #expect(ProviderAuthFlowPresentation.signInURL("javascript:alert(1)") == nil)
        #expect(ProviderAuthFlowPresentation.signInURL("http://auth.example.com/authorize") == nil)
        #expect(ProviderAuthFlowPresentation.signInURL("oppi://session/1") == nil)
    }

    @Test func customSchemeOAuthUsesWebAuthenticationSessionWhileLoopbackCopyAndDeviceCodeKeepSafari() throws {
        func mode(_ raw: String) throws -> ProviderAuthFlowPresentation.SignInBrowserMode {
            ProviderAuthFlowPresentation.signInBrowserMode(for: try #require(URL(string: raw)))
        }

        // Loopback callback flows (Anthropic browser, Codex browser, ChatGPT, OpenRouter) keep Safari
        // so remote phones can still copy a failed localhost redirect URL.
        #expect(
            try mode("https://claude.ai/oauth/authorize?client_id=c&redirect_uri=http%3A%2F%2Flocalhost%3A53692%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A1455%2Fauth%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://openrouter.ai/auth?callback_url=http%3A%2F%2Flocalhost%3A3000%2Fcallback")
                == .externalBrowser
        )
        // Custom-scheme callback URLs (RFC 3986 ASCII) pass the lowercased scheme to ASWebAuthenticationSession.
        #expect(
            try mode("https://provider.example/oauth/authorize?redirect_uri=oppi-auth%3A%2F%2Fcallback")
                == .webAuthenticationSession(callbackScheme: "oppi-auth")
        )
        #expect(
            try mode("https://provider.example/oauth/authorize?redirect_uri=Oppi%2BAuth.1-2%3A%2F%2Fcallback")
                == .webAuthenticationSession(callbackScheme: "oppi+auth.1-2")
        )
        // Copy-code (HTTPS callback page) and device-code (no callback URL) flows keep Safari.
        #expect(
            try mode("https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback")
                == .externalBrowser
        )
        #expect(try mode("https://github.com/login/device") == .externalBrowser)
        #expect(try mode("https://auth.openai.com/codex/device") == .externalBrowser)
        // Non-loopback HTTP, disallowed schemes, and non-ASCII schemes never trigger ASWebAuthenticationSession.
        #expect(
            try mode("https://provider.example/oauth?redirect_uri=http%3A%2F%2Fevil.example%2Fcb")
                == .externalBrowser
        )
        #expect(
            try mode("https://provider.example/oauth?redirect_uri=javascript%3Aalert(1)")
                == .externalBrowser
        )
        #expect(
            try mode("https://provider.example/oauth?redirect_uri=oppi-%C3%A9%3A%2F%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://provider.example/oauth?redirect_uri=%CF%80%3A%2F%2Fcallback")
                == .externalBrowser
        )
        #expect(
            try mode("https://provider.example/oauth?redirect_uri=oppi-%D9%A0%3A%2F%2Fcallback")
                == .externalBrowser
        )

        // Returned callback URL validation strictly matches the expected ASCII custom scheme.
        #expect(ProviderAuthFlowPresentation.matchesCallbackScheme(
            try #require(URL(string: "oppi-auth://callback?code=1")),
            expectedScheme: "oppi-auth"
        ))
        #expect(ProviderAuthFlowPresentation.matchesCallbackScheme(
            try #require(URL(string: "OPPI-AUTH://callback?code=1")),
            expectedScheme: "oppi-auth"
        ))
        #expect(!ProviderAuthFlowPresentation.matchesCallbackScheme(
            try #require(URL(string: "other-app://callback?code=1")),
            expectedScheme: "oppi-auth"
        ))
        #expect(!ProviderAuthFlowPresentation.matchesCallbackScheme(
            try #require(URL(string: "https://example.com/callback?code=1")),
            expectedScheme: "https"
        ))
    }
}
