import DictationCore
import Foundation
import os
import Speech
import Synchronization
import Testing
@testable import Oppi

@Suite("Dictation hint wiring", .serialized)
@MainActor
struct DictationHintWiringTests {
    @Test func analysisContextUsesGeneralTagAndCapsPhrases() {
        let overflow = (0..<120).map { "Hint\($0)" }
        let context = OnDeviceDictationAnalysisContext.make(phrases: overflow)
        let phrases = context.contextualStrings[.general] ?? []
        #expect(phrases.count == 100)
        #expect(phrases.first == "Hint0")
        #expect(phrases.last == "Hint99")
    }

    @Test func onDeviceClassicTakeGetsDictionaryHintsWithoutServerConsent() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/dictation/dictionary/global")
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp","kypu"],"revision":1}"#.utf8), response)
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.dictionaryFetchTimeout = fetchBoundOutOfTheWay
        manager.setEngineSelection(.init(mode: .onDevice))
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )
        try await manager.startRecording(source: "test")

        #expect(manager.activeEngine == .classicDictation)
        #expect(classicProvider.lastRequest?.vocabulary.phrases == ["Yuwp", "kypu"])
        #expect(!DictationDictionaryConsent.isEnabled(serverId: "server", provider: "xai"))
        await manager.cancelRecording()
    }

    @Test func serverDictationSkipsDictionaryFetchWhenConsentIsOff() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let serverId = "server-no-consent-\(UUID().uuidString)"
        var requestCount = 0
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { request in
            requestCount += 1
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp"],"revision":1,"provider":"xai"}"#.utf8), response)
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .remote))
        _ = manager.beginStandaloneComposer(
            serverId: serverId, credentials: testCredentials(host: "remote.example"), connection: connection
        )

        try await manager.startRecording(source: "test")
        #expect(manager.activeEngine == .serverDictation)
        #expect(requestCount == 0, "Server dictation must not fetch dictionary HTTP when consent is off")
        #expect(serverProvider.lastRequest?.vocabulary.phrases.isEmpty == true)
        await manager.cancelRecording()
    }

    @Test func serverDictationFetchesDictionaryWhenConsentIsOnAndBoundsStalledFetch() async throws {
        resetHintPreferences()
        let serverId = "server-consented-\(UUID().uuidString)"
        DictationDictionaryConsent.setEnabled(true, serverId: serverId, provider: "xai")
        defer {
            DictationDictionaryConsent.setEnabled(false, serverId: serverId, provider: "xai")
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        // Part 1: Fast consented fetch forwards hints.
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { request in
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp","Oppi"],"revision":1,"provider":"xai"}"#.utf8), response)
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.dictionaryFetchTimeout = fetchBoundOutOfTheWay
        manager.setEngineSelection(.init(mode: .remote))
        _ = manager.beginStandaloneComposer(
            serverId: serverId, credentials: testCredentials(host: "remote.example"), connection: connection
        )

        try await manager.startRecording(source: "test")
        #expect(serverProvider.lastRequest?.vocabulary.phrases == ["Yuwp", "Oppi"])
        await manager.cancelRecording()

        // Part 2: Stalled server times out at dictionaryFetchTimeout (not 15 s) and
        // startTime captures the dictionary wait in app.dictation_setup total_ms.
        TestURLProtocol.handler = { _ in
            throw TestURLProtocol.Held { _ in }
        }
        manager.dictionaryFetchTimeout = .milliseconds(80)
        let capture = TelemetryCapture()
        let wallStart = ContinuousClock.now
        try await capture.run {
            try await manager.startRecording(source: "test")
            await manager.cancelRecording()
        }
        let elapsedMs = wallStart.elapsedMs()
        #expect(elapsedMs >= 70 && elapsedMs < 2_000, "Stalled fetch should time out near 80 ms, got \(elapsedMs) ms")
        #expect(serverProvider.lastRequest?.vocabulary.phrases.isEmpty == true)
        let setups = capture.events(named: "app.dictation_setup")
        let totalMs = try #require(setups.first?.fields["total_ms"])
        #expect(totalMs >= 70, "startTime must be captured before dictionary fetch so total_ms includes it")
    }

    @Test func cohereTakeStartsWithoutWaitingForTheDictionary() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        let release = AsyncGate()
        let asks = OSAllocatedUnfairLock(initialState: 0)
        TestURLProtocol.handler = { request in
            // Hold the dictionary until the test releases it; the held request asks again then.
            if asks.withLock({ $0 += 1; return $0 }) == 1 {
                throw TestURLProtocol.Held { resume in
                    Task { await release.wait(); resume() }
                }
            }
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp","kypu"],"revision":1}"#.utf8), response)
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let cohereProvider = MockVoiceProvider(id: .cohere, engine: .cohere)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [cohereProvider]),
            routeResolver: VoiceInputRouteResolver(
                cohereGates: CohereRoutingGates(
                    isPlatformEnabled: { true },
                    isDeviceSupported: { true },
                    isModelReady: { true },
                    availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
                    thermalState: { .nominal }
                )
            ) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let cache = try makeDictionaryCache()
        cache.store(["Old"], serverId: "server", workspaceId: nil)
        manager.dictionaryCache = cache
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )

        // The take starts while the dictionary is still held, so it did not wait for it, and
        // it has the device's copy at once.
        manager.lateDictionaryFetchTimeout = fetchBoundOutOfTheWay
        try await manager.startRecording(source: "test")
        #expect(manager.activeEngine == .cohere)
        #expect(cohereProvider.lastRequest?.vocabulary.phrases == ["Old"])
        let late = try #require(cohereProvider.lastRequest?.lateVocabulary)
        let latestVocabulary = Mutex<[String]>([])
        let lateTask = Task {
            for await updated in late {
                latestVocabulary.withLock { $0 = updated.phrases }
            }
        }

        // The fetch that finishes during the take replaces it for the final pass and updates
        // the device's copy. The answer arrives on URLSession's queue, which a loaded gate can
        // hold for seconds.
        await release.open()
        #expect(await waitForMainActorCondition(timeout: .seconds(15)) {
            latestVocabulary.withLock { $0 } == ["Yuwp", "kypu"]
        })
        await lateTask.value
        #expect(cache.selection(serverId: "server", workspaceId: nil) == ["Yuwp", "kypu"])
        await manager.cancelRecording()
    }

    @Test(arguments: [true, false])
    func cohereBuiltInMicRetryPreservesLateVocabulary(arrivedBeforeRetry: Bool) async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let release = AsyncGate()
        let asks = OSAllocatedUnfairLock(initialState: 0)
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test",
            configuration: config
        )
        TestURLProtocol.handler = { req in
            if asks.withLock({ $0 += 1; return $0 }) == 1 {
                throw TestURLProtocol.Held { resume in
                    Task { await release.wait(); resume() }
                }
            }
            let url = testUnwrap(req.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp","kypu"],"revision":1}"#.utf8), response)
        }

        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)

        let attempt1Consumed = AsyncGate()
        let attempt1CancelTask = Mutex<Task<Void, Never>?>(nil)
        let attempt1Session = MockVoiceSession()
        attempt1Session.startError = VoiceInputError.audioCaptureUnavailable
        attempt1Session.startHandler = {
            if arrivedBeforeRetry {
                await release.open()
                await attempt1Consumed.wait()
            }
        }
        attempt1Session.cancelHandler = {
            if let task = attempt1CancelTask.withLock({ $0 }) {
                task.cancel()
                await task.value
            }
        }

        let attempt2Session = MockVoiceSession()
        let attempt2Vocabulary = Mutex<[String]>([])
        var attempt2LateTask: Task<Void, Never>?

        let cohereProvider = MockVoiceProvider(id: .cohere, engine: .cohere)
        cohereProvider.makeSessionHandler = { request, _ in
            if cohereProvider.makeSessionCallCount == 1 {
                if let late = request.lateVocabulary {
                    let task = Task {
                        for await _ in late {
                            await attempt1Consumed.open()
                        }
                    }
                    attempt1CancelTask.withLock { $0 = task }
                }
                return attempt1Session
            } else {
                if let late = request.lateVocabulary {
                    attempt2LateTask = Task {
                        for await updated in late {
                            attempt2Vocabulary.withLock { $0 = updated.phrases }
                        }
                    }
                }
                return attempt2Session
            }
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [cohereProvider]),
            routeResolver: VoiceInputRouteResolver(
                cohereGates: CohereRoutingGates(
                    isPlatformEnabled: { true },
                    isDeviceSupported: { true },
                    isModelReady: { true },
                    availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
                    thermalState: { .nominal }
                )
            ) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let cache = try makeDictionaryCache()
        cache.store(["Old"], serverId: "server", workspaceId: nil)
        manager.dictionaryCache = cache
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )

        manager.lateDictionaryFetchTimeout = fetchBoundOutOfTheWay
        try await manager.startRecording(source: "test")
        #expect(cohereProvider.makeSessionCallCount == 2)
        if !arrivedBeforeRetry {
            await release.open()
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(15)) {
            attempt2Vocabulary.withLock { $0 } == ["Yuwp", "kypu"]
        })
        await attempt2LateTask?.value
        await manager.cancelRecording()
    }

    @Test func onDeviceTakeUsesTheDeviceCopyWhenTheDictionaryReadStallsOrFails() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { _ in
            throw TestURLProtocol.Held { _ in }
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let cache = try makeDictionaryCache()
        cache.store(["Yuwp", "kypu"], serverId: "server", workspaceId: nil)
        manager.dictionaryCache = cache
        manager.dictionaryFetchTimeout = .milliseconds(80)
        manager.setEngineSelection(.init(mode: .onDevice))
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )

        try await manager.startRecording(source: "stalled")
        #expect(classicProvider.lastRequest?.vocabulary.phrases == ["Yuwp", "kypu"])
        await manager.cancelRecording()

        // A failed read uses the copy too, and leaves it as it was.
        TestURLProtocol.handler = { request in
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        try await manager.startRecording(source: "failed")
        #expect(classicProvider.lastRequest?.vocabulary.phrases == ["Yuwp", "kypu"])
        #expect(cache.selection(serverId: "server", workspaceId: nil) == ["Yuwp", "kypu"])
        await manager.cancelRecording()
    }

    @Test func freshDictionaryReadOverridesAndUpdatesTheDeviceCopy() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { request in
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":["Yuwp"],"revision":2}"#.utf8), response)
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let cache = try makeDictionaryCache()
        cache.store(["Old"], serverId: "server", workspaceId: nil)
        manager.dictionaryCache = cache
        manager.dictionaryFetchTimeout = fetchBoundOutOfTheWay
        manager.setEngineSelection(.init(mode: .onDevice))
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )

        try await manager.startRecording(source: "test")
        #expect(classicProvider.lastRequest?.vocabulary.phrases == ["Yuwp"])
        #expect(cache.selection(serverId: "server", workspaceId: nil) == ["Yuwp"])
        await manager.cancelRecording()
    }

    @Test func onDeviceStalledDictionaryFetchTimesOutWithinBound() async throws {
        resetHintPreferences()
        defer {
            resetHintPreferences()
            TestURLProtocol.handler = nil
        }

        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { _ in
            throw TestURLProtocol.Held { _ in }
        }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.dictionaryFetchTimeout = .milliseconds(80)
        manager.setEngineSelection(.init(mode: .onDevice))
        _ = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )

        let wallStart = ContinuousClock.now
        try await manager.startRecording(source: "test")
        let elapsedMs = wallStart.elapsedMs()
        #expect(elapsedMs >= 70 && elapsedMs < 2_000, "Stalled on-device fetch should time out near 80 ms, got \(elapsedMs) ms")
        #expect(manager.activeEngine == .classicDictation)
        #expect(classicProvider.lastRequest?.vocabulary.phrases.isEmpty == true)
        await manager.cancelRecording()
    }

    @Test func restoredChatUsesItsServerAfterDifferentServerStandalone() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        let chatCreds = testCredentials(host: "chat.example")
        let qsCreds = testCredentials(host: "qs.example")
        manager.activateTestChat(serverId: "chat", sessionId: "s1", credentials: chatCreds)

        let generation = manager.beginStandaloneComposer(
            serverId: "qs",
            credentials: qsCreds,
            connection: nil
        )
        try await manager.startRecording(source: "qs")
        #expect(classicProvider.lastServerCredentials?.host == "qs.example")
        await manager.cancelRecording()

        manager.endComposer(generation: generation)
        manager.activateTestChat(serverId: "chat", sessionId: "s1", credentials: chatCreds)
        try await manager.startRecording(source: "chat")
        #expect(classicProvider.lastServerCredentials?.host == "chat.example")
        await manager.cancelRecording()
    }

    @Test func dismissedInitializeDoesNotClaimAfterAwait() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let gate = AsyncGate()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        manager.activateTestChat(sessionId: "session-a")

        var dismissed = false
        var claimedGeneration: Int?
        let initTask = Task { @MainActor in
            await gate.wait()
            if dismissed { return }
            claimedGeneration = manager.beginStandaloneComposer(
                serverId: "qs",
                credentials: nil,
                connection: nil
            )
        }
        dismissed = true
        await gate.open()
        await initTask.value
        #expect(claimedGeneration == nil)

        try await manager.startRecording(source: "chat")
        #expect(
            manager._testComposerOwner
                == VoiceComposerOwner(serverId: "server-a", kind: .conversation(sessionId: "session-a"))
        )
        await manager.cancelRecording()
    }

    @Test func endComposerIsGenerationGuarded() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        manager.activateTestChat(sessionId: "session-a")
        let first = manager.beginStandaloneComposer(serverId: "qs", credentials: nil, connection: nil)
        let second = manager.beginStandaloneComposer(serverId: "qs2", credentials: nil, connection: nil)
        manager.endComposer(generation: first)
        try await manager.startRecording(source: "qs")
        #expect(
            manager._testComposerOwner
                == VoiceComposerOwner(serverId: "qs2", kind: .standalone)
        )
        await manager.cancelRecording()
        manager.endComposer(generation: second)
        manager.activateTestChat(sessionId: "session-a")
        try await manager.startRecording(source: "chat")
        #expect(
            manager._testComposerOwner
                == VoiceComposerOwner(serverId: "server-a", kind: .conversation(sessionId: "session-a"))
        )
        await manager.cancelRecording()
    }

    @Test func extensionEditorPrepareOmitsChatVocabularyAndUsesEditorServer() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let chat = await testDictationServer(host: "chat.example")
        let editor = await testDictationServer(host: "editor.example")
        manager.activateTestChat(
            serverId: "server-a",
            sessionId: "session-a",
            credentials: chat.credentials,
            connection: chat.connection
        )
        try await manager.startRecording(source: "negative_control")
        #expect(classicProvider.lastServerCredentials?.host == "chat.example")
        #expect(classicProvider.lastServerConnection === chat.connection)
        await manager.cancelRecording()

        var textBeforeRecording: String?
        var suppressKeyboard = false
        var focusRequestID = 0
        try await ComposerShared.startVoiceInput(
            manager: manager,
            keyboardLanguage: nil,
            owner: .expandedComposer,
            baseText: "",
            setTextBeforeRecording: { textBeforeRecording = $0 },
            setSuppressKeyboard: { suppressKeyboard = $0 },
            getFocusRequestID: { focusRequestID },
            setFocusRequestID: { focusRequestID = $0 },
            prepare: {
                _ = ComposerShared.prepareStandaloneVoiceInput(
                    manager: manager,
                    serverId: "server-b",
                    credentials: editor.credentials,
                    connection: editor.connection,
                    playbackInterrupter: nil
                )
            }
        )

        #expect(classicProvider.lastServerCredentials?.host == "editor.example")
        #expect(classicProvider.lastServerConnection === editor.connection)
        #expect(
            manager.activeRecordingSource
                == ComposerShared.VoiceInputOwner.expandedComposer.rawValue
        )
        #expect(
            manager._testComposerOwner
                == VoiceComposerOwner(serverId: "server-b", kind: .standalone)
        )
        #expect(manager.activeSessionId == nil)
        await manager.cancelRecording()
    }

    @Test func queuedDismissCancelDoesNotCancelNewerTake() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let dismissGate = AsyncGate()
        let prepareGate = AsyncGate()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            await prepareGate.wait()
            return DictationPreparation()
        }
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let oldGeneration = manager.beginStandaloneComposer(
            serverId: "old",
            credentials: nil,
            connection: nil
        )
        let oldIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: oldGeneration
        )
        #expect(oldIdentity == nil)
        manager.endComposer(generation: oldGeneration)

        let deferredDismiss = Task { @MainActor in
            await dismissGate.wait()
            await ComposerShared.cancelVoiceInputOnDismiss(
                manager: manager,
                matching: oldIdentity
            )
        }

        let newOwner = VoiceComposerOwner(serverId: "new", kind: .standalone)
        let newGeneration = manager.beginStandaloneComposer(
            serverId: "new",
            credentials: nil,
            connection: nil
        )
        let startTask = Task { @MainActor in
            try await manager.startRecording(
                source: ComposerShared.VoiceInputOwner.inboxComposer.rawValue
            )
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 1
        })
        let newIdentity = manager.currentCaptureTakeIdentity()
        #expect(newIdentity != nil)
        #expect(manager._testComposerOwner == newOwner)

        let delayedOldIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: oldGeneration
        )
        #expect(delayedOldIdentity == nil)
        #expect(delayedOldIdentity != newIdentity)

        await dismissGate.open()
        await deferredDismiss.value
        await ComposerShared.cancelVoiceInputOnDismiss(
            manager: manager,
            matching: delayedOldIdentity
        )
        #expect(manager.state == .preparingModel)
        #expect(classicProvider.cancelPreparationCallCount == 0)
        #expect(session.cancelCallCount == 0)
        #expect(manager.currentCaptureTakeIdentity() == newIdentity)
        #expect(manager._testComposerOwner == newOwner)

        await prepareGate.open()
        try await startTask.value
        #expect(manager.state == .recording)
        #expect(
            manager.activeRecordingSource
                == ComposerShared.VoiceInputOwner.inboxComposer.rawValue
        )
        #expect(session.cancelCallCount == 0)
        #expect(manager._testComposerGeneration == newGeneration)
        await manager.cancelRecording()
    }

    @Test func matchingDismissCancelStillCancelsTheRetiringTake() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        let generation = manager.beginStandaloneComposer(serverId: "old", credentials: nil, connection: nil)
        try await manager.startRecording(source: ComposerShared.VoiceInputOwner.inboxComposer.rawValue)
        let identity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: generation
        )
        #expect(identity != nil)
        #expect(identity?.composerGeneration == generation)

        await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: identity)
        #expect(manager.state == .idle)
        #expect(session.cancelCallCount == 1)
        #expect(manager.currentCaptureTakeIdentity() == nil)
    }

    @Test func deferredDismissCancelsActiveTakeAfterLaterOwnerClaimsWithoutStarting() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let dismissGate = AsyncGate()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let oldGeneration = manager.beginStandaloneComposer(
            serverId: "old",
            credentials: nil,
            connection: nil
        )
        try await manager.startRecording(
            source: ComposerShared.VoiceInputOwner.inboxComposer.rawValue
        )
        let oldIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: oldGeneration
        )
        #expect(oldIdentity != nil)
        #expect(oldIdentity?.composerGeneration == oldGeneration)
        manager.endComposer(generation: oldGeneration)

        let deferredDismiss = Task { @MainActor in
            await dismissGate.wait()
            await ComposerShared.cancelVoiceInputOnDismiss(
                manager: manager,
                matching: oldIdentity
            )
        }

        let newOwner = VoiceComposerOwner(
            serverId: "chat",
            kind: .conversation(sessionId: "s1")
        )
        _ = manager.activateConversationComposer(
            serverId: "chat",
            sessionId: "s1",
            credentials: nil,
            connection: nil
        )
        #expect(manager.state == .recording)
        #expect(manager._testComposerOwner == newOwner)
        #expect(manager._testComposerGeneration != oldGeneration)
        #expect(manager.currentCaptureTakeIdentity() == oldIdentity)
        #expect(
            ComposerShared.takeIdentityForDismissedComposer(
                manager: manager,
                generation: oldGeneration
            ) == oldIdentity
        )

        await dismissGate.open()
        await deferredDismiss.value
        #expect(manager.state == .idle)
        #expect(session.cancelCallCount == 1)
        #expect(manager.currentCaptureTakeIdentity() == nil)
        #expect(manager._testComposerOwner == newOwner)
    }

    @Test func deferredDismissCancelsPreparingTakeAfterLaterOwnerClaimsWithoutStarting() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let dismissGate = AsyncGate()
        let prepareGate = AsyncGate()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            await prepareGate.wait()
            return DictationPreparation()
        }
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let oldGeneration = manager.beginStandaloneComposer(
            serverId: "old",
            credentials: nil,
            connection: nil
        )
        let startTask = Task { @MainActor in
            try await manager.startRecording(
                source: ComposerShared.VoiceInputOwner.inboxComposer.rawValue
            )
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 1
        })
        let oldIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: oldGeneration
        )
        #expect(oldIdentity != nil)
        manager.endComposer(generation: oldGeneration)

        let deferredDismiss = Task { @MainActor in
            await dismissGate.wait()
            await ComposerShared.cancelVoiceInputOnDismiss(
                manager: manager,
                matching: oldIdentity
            )
        }

        _ = manager.activateConversationComposer(
            serverId: "chat",
            sessionId: "s1",
            credentials: nil,
            connection: nil
        )
        #expect(manager.state == .preparingModel)
        #expect(manager._testComposerGeneration != oldGeneration)
        #expect(manager.currentCaptureTakeIdentity() == oldIdentity)

        await dismissGate.open()
        await deferredDismiss.value
        #expect(manager.state == .idle)
        #expect(classicProvider.cancelPreparationCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(manager.currentCaptureTakeIdentity() == nil)

        await prepareGate.open()
        try await startTask.value
        #expect(manager.state == .idle)
        #expect(session.startCallCount == 0)
    }

    // The waits on the held read have no deadline of their own: a regression that never asks
    // fails here instead of hanging the shard.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func dismissDuringDictionaryFetchNeverStartsCapture(cancelBeforeReply: Bool) async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let entered = AsyncGate()
        let release = AsyncGate()
        let asks = OSAllocatedUnfairLock(initialState: 0)
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let api = try APIClient(
            baseURL: #require(URL(string: "http://localhost:7749")),
            token: "sk_test", configuration: config
        )
        TestURLProtocol.handler = { request in
            // Hold the first ask until `release` (Held never blocks the thread URLSession
            // shares with other requests); the double asks again then, and gets the answer.
            if asks.withLock({ $0 += 1; return $0 }) == 1 {
                Task { await entered.open() }
                throw TestURLProtocol.Held { resume in
                    Task { await release.wait(); resume() }
                }
            }
            let url = testUnwrap(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(#"{"phrases":[],"revision":0}"#.utf8), response)
        }
        defer { TestURLProtocol.handler = nil }
        let connection = ServerConnection()
        connection.setAPIClientForTesting(api)
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        // The dismiss must land while the read is held, not after the bound gave up on it.
        manager.dictionaryFetchTimeout = fetchBoundOutOfTheWay
        manager.setEngineSelection(.init(mode: .onDevice))
        let generation = manager.beginStandaloneComposer(
            serverId: "server", credentials: nil, connection: connection
        )
        let start = Task { @MainActor in
            try await manager.startRecording(source: "test")
        }
        await entered.wait()
        let identity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager, generation: generation
        )
        #expect(identity != nil)
        manager.endComposer(generation: generation)
        if cancelBeforeReply {
            await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: identity)
        }
        await release.open()
        _ = try? await start.value
        if !cancelBeforeReply {
            await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: identity)
        }
        #expect(manager.state == .idle)
        #expect(provider.prepareSessionCallCount == 0)
        #expect(manager.currentCaptureTakeIdentity() == nil)
    }

    @Test func nilClaimedComposerDoesNotInheritPreviousOwnerCredentials() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        let previous = await testDictationServer(host: "old.example")
        manager.activateTestChat(
            serverId: "old",
            sessionId: "session-old",
            credentials: previous.credentials,
            connection: previous.connection
        )
        _ = manager.beginStandaloneComposer(
            serverId: "new",
            credentials: nil,
            connection: nil
        )
        try await manager.startRecording(source: ComposerShared.VoiceInputOwner.inboxComposer.rawValue)

        #expect(classicProvider.lastServerCredentials == nil)
        #expect(classicProvider.lastServerConnection == nil)
        #expect(
            manager._testComposerOwner
                == VoiceComposerOwner(serverId: "new", kind: .standalone)
        )
        await manager.cancelRecording()
    }

    @Test func frozenTakeValidationIgnoresLiveMutationDuringPermissionWait() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let gate = AsyncGate()
        let entered = AsyncGate()
        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.hasMicPermission = false
        systemAccess.requestMicPermissionHandler = {
            // The answer is what this test holds still. The ask is the signal
            // that the take is frozen and the live credentials may change.
            await entered.open()
            await gate.wait()
            return true
        }
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))

        let original = await testDictationServer(host: "frozen.example")
        let mutated = await testDictationServer(host: "mutated.example")
        manager.activateTestChat(
            serverId: "frozen",
            sessionId: "s1",
            credentials: original.credentials,
            connection: original.connection
        )
        let startTask = Task { @MainActor in
            try await manager.startRecording(
                source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue
            )
        }
        await entered.wait()
        #expect(systemAccess.requestMicPermissionCallCount == 1)
        manager.setServerCredentials(mutated.credentials)
        manager.setServerConnection(nil)
        await gate.open()
        try await startTask.value

        #expect(serverProvider.prepareSessionCallCount == 1)
        #expect(serverProvider.lastServerCredentials?.host == "frozen.example")
        #expect(serverProvider.lastServerConnection === original.connection)
        #expect(manager.state == .recording)
        await manager.cancelRecording()
    }

    @Test func quickSessionReconfigureWhileRecordingStillDismissesTheActiveTake() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        var voiceComposerGeneration: Int? = configureQuickSessionVoiceInput(
            manager: manager,
            serverId: "qs-1",
            ownedGeneration: nil
        )
        try await manager.startRecording(
            source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue
        )
        #expect(manager.state == .recording)
        #expect(manager.activeRecordingSource == ComposerShared.VoiceInputOwner.inlineComposer.rawValue)
        let takeBeforeReconfigure = manager.currentCaptureTakeIdentity()
        #expect(takeBeforeReconfigure != nil)
        #expect(takeBeforeReconfigure?.composerGeneration == voiceComposerGeneration)

        // Production selectWorkspace → configureVoiceInputForSelectedServer.
        // Must use the model's stored generation, not a stashed G1 copy.
        voiceComposerGeneration = configureQuickSessionVoiceInput(
            manager: manager,
            serverId: "qs-2",
            ownedGeneration: voiceComposerGeneration
        )

        await dismissQuickSessionComposer(
            manager: manager,
            generation: &voiceComposerGeneration
        )
        #expect(manager.state == .idle)
        #expect(session.cancelCallCount == 1)
        #expect(manager.currentCaptureTakeIdentity() == nil)
    }

    @Test func quickSessionReconfigureWhilePreparingStillDismissesTheActiveTake() async throws {
        resetHintPreferences()
        defer { resetHintPreferences() }

        let prepareGate = AsyncGate()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            await prepareGate.wait()
            return DictationPreparation()
        }
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        var voiceComposerGeneration: Int? = configureQuickSessionVoiceInput(
            manager: manager,
            serverId: "qs-1",
            ownedGeneration: nil
        )
        let startTask = Task { @MainActor in
            try await manager.startRecording(
                source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue
            )
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 1
        })
        let takeBeforeReconfigure = manager.currentCaptureTakeIdentity()
        #expect(takeBeforeReconfigure != nil)
        #expect(takeBeforeReconfigure?.composerGeneration == voiceComposerGeneration)

        voiceComposerGeneration = configureQuickSessionVoiceInput(
            manager: manager,
            serverId: "qs-2",
            ownedGeneration: voiceComposerGeneration
        )

        await dismissQuickSessionComposer(
            manager: manager,
            generation: &voiceComposerGeneration
        )
        #expect(manager.state == .idle)
        #expect(classicProvider.cancelPreparationCallCount == 1)
        #expect(session.startCallCount == 0)
        #expect(session.cancelCallCount == 0)
        #expect(manager.currentCaptureTakeIdentity() == nil)

        await prepareGate.open()
        try? await startTask.value
        #expect(manager.state == .idle)
        #expect(session.startCallCount == 0)
        await manager.cancelRecording()
    }
}

@Suite("Dictation contextual string bounds")
struct DictationContextualStringBoundsTests {
    @Test func preparedKeepsSpacedPhrasesAndDropsIllegalOnes() {
        let prepared = DictationContextualStrings.prepared([
            "  Foo Bar  ",
            "",
            "   ",
            "ok\nbad",
            "Alpha\n",
            "\u{FEFF}",
            "\u{200B}",
            "\u{00A0}",
            "Yuwp",
        ])
        #expect(prepared == ["Foo Bar", "Yuwp"])
    }

    @Test func preparedTrimsSharedBlankPolicyAndKeepsMixedPhrases() {
        #expect(DictationContextualStrings.prepared(["\u{FEFF}Foo\u{FEFF}"]) == ["Foo"])
        #expect(DictationContextualStrings.prepared(["Foo\u{00A0}Bar"]) == ["Foo\u{00A0}Bar"])
    }

    @Test func preparedCapsPhraseCountAndUTF8Budget() {
        let overflow = (0..<120).map { "p\($0)" }
        #expect(DictationContextualStrings.prepared(overflow).count == 100)

        let tooLong = String(repeating: "é", count: 129)
        #expect(tooLong.utf8.count == 258)
        #expect(DictationContextualStrings.prepared([tooLong, "ok"]).contains("ok"))
        #expect(!DictationContextualStrings.prepared([tooLong, "ok"]).contains(tooLong))
    }
}

@MainActor
private extension VoiceInputManager {
    func activateTestChat(
        serverId: String = "server-a",
        sessionId: String = "session-a",
        credentials: ServerCredentials? = nil,
        connection: ServerConnection? = nil
    ) {
        _ = activateConversationComposer(
            serverId: serverId,
            sessionId: sessionId,
            credentials: credentials,
            connection: connection
        )
    }
}

/// A dictionary-fetch bound no test reaches. The production bound (350 ms) is wall clock,
/// and on a loaded gate URLSession hands a request to `TestURLProtocol` seconds after the
/// take asked, while the main actor keeps time: the bound fires first and the take starts
/// without hints. A test about the hints, or about a dismiss during the read, waits for
/// the stub's answer instead.
private let fetchBoundOutOfTheWay: Duration = .seconds(60)

private func testCredentials(host: String) -> ServerCredentials {
    ServerCredentials(host: host, port: 7749, token: "tok", name: host)
}

@MainActor
private func testDictationServer(host: String) async -> (credentials: ServerCredentials, connection: ServerConnection) {
    let credentials = testCredentials(host: host)
    let connection = ServerConnection()
    _ = await configureTestConnection(connection, credentials: credentials)
    connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
    return (credentials, connection)
}

@MainActor
private func resetHintPreferences() {
    AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
    // A take that read the dictionary keeps a copy: the next test starts without one.
    DictationDictionaryCache.shared.forget(serverId: "server")
    DictationDictionaryCache.shared.resumeServer("server")
}

/// A dictionary copy in defaults of its own.
@MainActor
private func makeDictionaryCache() throws -> DictationDictionaryCache {
    let defaults = try #require(UserDefaults(suiteName: "DictationDictionaryCache.\(UUID().uuidString)"))
    return DictationDictionaryCache(defaults: defaults)
}

private func restorePreference(_ value: Any?, forKey key: String) {
    if let value {
        UserDefaults.standard.set(value, forKey: key)
    } else {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// Production Quick Session configureVoiceInputForSelectedServer bookkeeping.
/// Passes the model's stored generation through the standalone claim helper.
@MainActor
private func configureQuickSessionVoiceInput(
    manager: VoiceInputManager,
    serverId: String,
    ownedGeneration: Int?
) -> Int {
    ComposerShared.prepareStandaloneVoiceInput(
        manager: manager,
        serverId: serverId,
        credentials: nil,
        connection: nil,
        playbackInterrupter: nil,
        ownedGeneration: ownedGeneration
    )
}

/// Production Quick Session teardown identity path.
@MainActor
private func dismissQuickSessionComposer(
    manager: VoiceInputManager,
    generation: inout Int?
) async {
    let takeIdentity = ComposerShared.takeIdentityForDismissedComposer(
        manager: manager,
        generation: generation
    )
    if let current = generation {
        manager.endComposer(generation: current)
        generation = nil
    }
    await ComposerShared.cancelVoiceInputOnDismiss(
        manager: manager,
        matching: takeIdentity
    )
}
