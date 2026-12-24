import DictationAudio
import DictationCore
import DictationRemote
import Foundation
import Synchronization
import Testing
@testable import Oppi

@Suite("Dictation server entry")
struct DictationServerEntryTests {
    @Test func aCodeGivesAddressAndKeyAndNothingElse() throws {
        let entry = try DictationServerEntry(code: """
        {"base_url":"https://Speech.example.com/v1/","api_key":"made-up-key","model":"made-up-live","name":"Studio"}
        """)
        #expect(entry.url.absoluteString == "https://speech.example.com/v1")
        #expect(entry.key == "made-up-key")
    }

    @Test(arguments: [
        ("https://speech.example.com:8443/asr/", "https://speech.example.com:8443/asr"),
        (" speech.example.com\n", "https://speech.example.com"),
        ("http://127.0.0.1:17970", "http://127.0.0.1:17970"),
        ("http://localhost:17970", "http://localhost:17970"),
        ("http://[::1]:17970", "http://[::1]:17970"),
        (#"{"base_url":"https://speech.example.com"}"#, "https://speech.example.com"),
    ])
    func pastedAddresses(text: String, address: String) throws {
        let entry = try DictationServerEntry(pasted: text)
        #expect(entry.url.absoluteString == address)
        #expect(entry.key == nil)
    }

    @Test(arguments: [
        ("", DictationServerEntry.Problem.noAddress),
        ("two words", .badAddress),
        ("http://speech.example.com", .notHTTPS),
        ("http://127.0.0.1.example.com", .notHTTPS),
        ("ftp://speech.example.com", .notHTTPS),
        ("https://user@speech.example.com", .badAddress),
        ("https://speech.example.com/?key=abc", .badAddress),
        (#"{"url":"https://speech.example.com"}"#, .notACode),
        (#"{"base_url":"http://speech.example.com","api_key":"abc"}"#, .notHTTPS),
        (#"{"base_url":"https://speech.example.com","api_key":"a\r\nX-Other: b"}"#, .badKey),
    ])
    func refusesTheRest(text: String, problem: DictationServerEntry.Problem) {
        #expect(throws: problem) { try DictationServerEntry(pasted: text) }
    }

    /// A poster's web address is not a server's code.
    @Test func aScanTakesOnlyACode() {
        #expect(throws: DictationServerEntry.Problem.notACode) { try DictationServerEntry(code: "https://speech.example.com") }
    }
}

@Suite("Dictation server check")
struct DictationServerCheckTests {
    private func target(
        _ standIn: DictationServerStandIn, key: String? = DictationServerStandIn.key, model: String? = nil
    ) -> DictationServerTarget {
        DictationServerTarget(
            server: DictationServer(id: UUID(), url: standIn.url, hasKey: key != nil, model: model), key: key
        )
    }

    private func problem(of target: DictationServerTarget) async -> DictationServerProblem? {
        do {
            return try await target.check().problem
        } catch {
            return DictationServerProblem(error)
        }
    }

    @Test func worksWithAndWithoutAList() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        #expect(try await target(standIn).check() == .init(models: ["made-up-live", "made-up-whole"]))
        standIn.change { $0.models = nil }
        #expect(try await target(standIn).check() == .init())
        #expect(standIn.requests.allSatisfy { $0.key == "Bearer \(DictationServerStandIn.key)" })
        #expect(standIn.events.allSatisfy { $0["type"] as? String == "session.update" }, "no audio")
    }

    /// Some keys may dictate but not list models.
    @Test func aRefusedListAloneIsNoProblem() async throws {
        let standIn = try await DictationServerStandIn.start(.init(instead: {
            $0.path == "/v1/models" ? .answer(.refusal(403, "Missing scope.")) : nil
        }))
        defer { standIn.stop() }
        #expect(await problem(of: target(standIn)) == nil)
    }

    @Test func saysWhatIsWrong() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        #expect(await problem(of: target(standIn, key: "other")) == .keyRefused)
        standIn.change { $0.needsModel = true }
        #expect(await problem(of: target(standIn)) == .needsModel)
        #expect(await problem(of: target(standIn, model: "made-up-live")) == nil)
        standIn.change { $0.instead = { _ in .answer(.init(body: "<html>Welcome</html>")) } }
        #expect(await problem(of: target(standIn)) == .notTranscription)
        standIn.change { $0.instead = { _ in .answer(.init(status: 404, body: "nothing here")) } }
        #expect(await problem(of: target(standIn)) == .notTranscription)
        standIn.change { $0.instead = { _ in .hangUp } }
        #expect(await problem(of: target(standIn)) == .unreachable)
    }

    /// Following one would hand the key to whatever the answer names.
    @Test(arguments: [301, 302, 307, 308])
    func aRedirectNeverGetsTheKey(status: Int) async throws {
        let elsewhere = try await DictationServerStandIn.start()
        let standIn = try await DictationServerStandIn.start(.init(instead: { [url = elsewhere.url] in
            .answer(.init(status: status, headers: ["Location": url.absoluteString + $0.path]))
        }))
        defer { standIn.stop(); elsewhere.stop() }
        #expect(await problem(of: target(standIn)) == .notTranscription)
        let kept = DictationKeptAudio(pcm16: Data(count: 16_000), sampleRate: 16_000)
        let connection = try await target(standIn).connect()
        defer { connection.session.finishTasksAndInvalidate() }
        await #expect(throws: TranscriptionServerError.self) {
            try await RecordingTranscriptionFallback(server: connection.server, next: nil).transcribe(kept, locale: Locale(identifier: "en-US"))
        }
        #expect(Set(standIn.requests.map(\.path)) == ["/v1/models", DictationServerStandIn.livePath, DictationServerStandIn.recordingsPath])
        #expect(elsewhere.requests.isEmpty)
    }

    /// Oppi's own Tailscale is asked to come up, and with no route the request never leaves.
    @Test func aTailscaleAddressWaitsForARoute() async throws {
        let asked = Mutex(0)
        let gate = RexTailnetGate(possible: { true }, ready: { _ in asked.withLock { $0 += 1 }; return false })
        let url = try #require(URL(string: "https://studio.example.ts.net"))
        let target = DictationServerTarget(
            server: DictationServer(id: UUID(), url: url, hasKey: true), key: "abcd", tailnet: gate
        )
        #expect(await problem(of: target) == .unreachable)
        #expect(asked.withLock { $0 } == 1)
        #expect(DictationServerProblem.unreachable.explanation(host: "studio.example.ts.net", device: "iPhone").contains("Tailscale"))
        #expect(!DictationServerProblem.unreachable.explanation(host: "speech.example.com", device: "iPhone").contains("Tailscale"))
    }

    /// A session that is never ended stays for the life of the app.
    @Test func aSessionEndsWithItsTransport() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        final class End: NSObject, URLSessionDelegate {
            let ended = Mutex(false)
            func urlSession(_: URLSession, didBecomeInvalidWithError _: (any Error)?) { ended.withLock { $0 = true } }
        }
        let end = End()
        do {
            let session = URLSession(configuration: .ephemeral, delegate: end, delegateQueue: nil)
            let server = try TranscriptionServer(baseURL: standIn.url, apiKey: DictationServerStandIn.key, session: session)
            let transport = DictationServerTarget.live(.init(server: server, withoutKeywords: server, session: session))
            _ = try await transport.start(vocabulary: [], language: nil)
            #expect(!end.ended.withLock { $0 }, "not while the transport can still use it")
            transport.cancel()
        }
        for _ in 0 ..< 200 where !end.ended.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(25)) }
        #expect(end.ended.withLock { $0 })
    }
}

@Suite("Dictation server store")
@MainActor
struct DictationServerStoreTests {
    @Test func savingKeepsTheKeyInTheKeychainOnlyAndRemovingClearsEverything() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let defaults = try #require(UserDefaults(suiteName: "DictationServerTests.\(UUID().uuidString)"))
        // The real Keychain, under a service of its own.
        let keys = DictationServerKeyStorage.keychain(service: "oppi.tests.dictation-server.\(UUID().uuidString)")
        defer { try? keys.delete() }
        let store = makeDictationServerStore(keys: keys, defaults: defaults)
        try store.save(standIn.entry, model: " made-up-live ", recordingModel: "")
        await store.check()

        #expect(store.status == .works)
        #expect(store.models == ["made-up-live", "made-up-whole"])
        #expect(store.server?.model == "made-up-live")
        #expect(store.server?.recordingModel == nil)
        #expect(AppPreferenceStore.Voice.engineSelection(in: defaults).mode == .customServer)
        #expect(try keys.load() == DictationServerStandIn.key)
        let stored = defaults.dictionaryRepresentation().values.map { value in
            (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
        }
        #expect(!stored.contains { $0.contains(DictationServerStandIn.key) })
        #expect(makeDictationServerStore(keys: keys, defaults: defaults).server == store.server, "a relaunch keeps it")

        let consent = AISharingConsent(defaults: defaults)
        let recipient = try #require(store.server?.consentRecipient)
        consent.grant(recipient, serverId: DictationServer.consentScope)
        try store.remove()
        #expect(store.server == nil)
        #expect(!store.takesDictation)
        #expect(try keys.load() == nil)
        #expect(consent.grants.isEmpty)
        #expect(AppPreferenceStore.Voice.engineSelection(in: defaults).mode == .onDevice)
        #expect(!defaults.dictionaryRepresentation().keys.contains { $0.contains("dictationServer") })
    }

    /// The saved key belongs to its address: a new one gets it only when it is entered again.
    @Test func anotherAddressNeverGetsTheOldKey() async throws {
        let old = try await DictationServerStandIn.start()
        let new = try await DictationServerStandIn.start()
        defer { old.stop(); new.stop() }
        let keys = DictationServerTestKeys()
        let store = makeDictationServerStore(keys: keys.storage)
        try store.save(old.entry)
        await store.check()
        try store.save(try DictationServerEntry(address: old.url.absoluteString, key: ""))
        #expect(keys.key == DictationServerStandIn.key, "at the same address no key keeps the one it has")

        try store.save(try DictationServerEntry(address: new.url.absoluteString, key: ""))
        await store.check()
        #expect(keys.key == nil)
        #expect(!new.requests.isEmpty)
        #expect(new.requests.allSatisfy { $0.key == nil })
        #expect(store.status == .failed(.keyRefused))
    }

    @Test func aModelAnswersAServerThatNeedsOne() async throws {
        let standIn = try await DictationServerStandIn.start(.init(needsModel: true))
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        try store.save(standIn.entry)
        await store.check()
        #expect(store.status == .failed(.needsModel))
        #expect(store.models == ["made-up-live", "made-up-whole"], "the choices show when one is needed")
        #expect(!store.takesDictation)
        #expect(store.server != nil)
        store.setModel("made-up-live")
        #expect(store.takesDictation, "what was wrong before says nothing about the new choice")
        await store.check()
        #expect(store.status == .works)
    }

    /// A check opens a session; the person's Words go along only once they allowed the server.
    @Test func aCheckSendsWordsOnlyWithConsent() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let defaults = try #require(UserDefaults(suiteName: "DictationServerTests.\(UUID().uuidString)"))
        let words = DictationWordsStore(defaults: defaults)
        words.add(["Quill"])
        let store = makeDictationServerStore(defaults: defaults, words: words)
        try store.save(standIn.entry)
        await store.check()
        #expect(store.status == .works)
        #expect(standIn.events.allSatisfy { !"\($0)".contains("Quill") })
        let recipient = try #require(store.server?.consentRecipient)
        AISharingConsent(defaults: defaults).grant(recipient, serverId: DictationServer.consentScope)
        await store.check()
        #expect(standIn.events.contains { "\($0)".contains("Quill") })
    }

    /// Saving a server makes it the engine; removing it gives back the one before.
    @Test func removingGivesBackTheEngineSavingReplaced() throws {
        let defaults = try #require(UserDefaults(suiteName: "DictationServerTests.\(UUID().uuidString)"))
        AppPreferenceStore.Voice.setEngineSelection(.init(mode: .remote, onDeviceModel: .cohereNano), in: defaults)
        let store = makeDictationServerStore(defaults: defaults)
        try store.save(try DictationServerEntry(address: "http://127.0.0.1:9", key: "one"))
        try store.save(try DictationServerEntry(address: "http://127.0.0.1:9", key: "two"))
        #expect(AppPreferenceStore.Voice.engineSelection(in: defaults).mode == .customServer)
        try store.remove()
        #expect(AppPreferenceStore.Voice.engineSelection(in: defaults) == .init(mode: .remote, onDeviceModel: .cohereNano))
    }

    @Test func aKeyLostInARestoreIsSaidAndNothingIsAsked() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let keys = DictationServerTestKeys()
        let store = makeDictationServerStore(keys: keys.storage)
        try store.save(standIn.entry)
        await store.check()
        let asked = standIn.requests.count
        keys.key = nil
        await store.check()
        #expect(store.status == .failed(.keyMissing))
        #expect(standIn.requests.count == asked)
    }

    /// Two checks overlap and the first one's answer comes last: the later check knows better.
    @Test func aLateAnswerDoesNotReplaceANewerOne() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        try store.save(standIn.entry)
        await store.check()
        let count = Mutex(0)
        let released = DispatchSemaphore(value: 0)
        standIn.change { setup in
            setup.instead = { _ in
                guard count.withLock({ $0 += 1; return $0 == 1 }) else { return .hangUp }
                released.wait()
                return nil
            }
        }
        let slow = Task { await store.check() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { count.withLock { $0 } == 1 })
        await store.check()
        #expect(store.status == .failed(.unreachable))
        released.signal()
        await slow.value
        #expect(store.status == .failed(.unreachable))
    }
}

/// Takes as the composers start them, over a stand-in server and test microphones.
@Suite("Dictation server takes")
@MainActor
struct DictationServerTakeTests {
    @MainActor
    private final class Setup {
        let standIn: DictationServerStandIn
        let store: DictationServerStore
        let manager: VoiceInputManager
        let system = MockVoiceInputSystemAccess()
        let apple = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let words: DictationWordsStore
        let offline: TestOfflinePass
        private(set) var microphones: [ServerTestMicrophone] = []

        /// `provider` stands in for the real one, to fail a start by hand.
        init(
            _ standIn: DictationServerStandIn, provider: MockVoiceProvider? = nil, checked: Bool = true,
            model: String? = nil, words listed: [String] = [],
            offline answer: Result<String, TestVoiceError> = .success("kept words")
        ) async throws {
            self.standIn = standIn
            let defaults = testUnwrap(UserDefaults(suiteName: "DictationServerTests.\(UUID().uuidString)"))
            offline = TestOfflinePass(answer: answer)
            words = DictationWordsStore(defaults: defaults)
            words.add(listed)
            store = makeDictationServerStore(defaults: defaults, words: words)
            @MainActor final class Slot { weak var setup: Setup? }
            let slot = Slot()
            let engine: any DictationEngine = provider ?? DictationServerProvider(
                store: store,
                audioSourceFactory: {
                    let microphone = ServerTestMicrophone(initialSeconds: 0.5)
                    slot.setup?.microphones.append(microphone)
                    return microphone
                },
                offlineFallback: offline
            )
            manager = VoiceInputManager(
                providerRegistry: VoiceProviderRegistry(providers: [apple, engine]),
                systemAccess: system,
                dictationServer: store,
                words: words
            )
            manager.captureRebuildSettleDelay = .zero
            manager.setEngineSelection(.init(mode: .customServer))
            slot.setup = self
            try store.save(standIn.entry, model: model)
            // The mock asks nobody, so the grant a real answer leaves is made here.
            if let recipient = store.server?.consentRecipient {
                AISharingConsent(defaults: defaults).grant(recipient, serverId: DictationServer.consentScope)
            }
            if checked { await store.check() }
        }

        /// In the local home: no paired server at all.
        func start() async throws {
            _ = manager.beginLocalComposer()
            try await manager.startRecording(keyboardLanguage: "de-DE", source: "test")
        }

        func hears(_ text: String) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) { self.manager.currentTranscript == text }
        }

        var recordings: [DictationServerStandIn.Request] {
            standIn.requests.filter { $0.path == DictationServerStandIn.recordingsPath }
        }
    }

    private func transcription(_ update: [String: Any]?) -> [String: Any]? {
        let session = update?["session"] as? [String: Any]
        return ((session?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any]
    }

    private func updates(_ standIn: DictationServerStandIn) -> [[String: Any]] {
        standIn.events.filter { $0["type"] as? String == "session.update" }
    }

    /// Words reach the server live and with a whole recording; what the API refuses stays out.
    @Test func wordsGoAsKeywords() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn, words: ["Quill", "a<b", "Åsa Lindqvist"])
        try await setup.start()
        #expect(await setup.hears("hello"))
        #expect(transcription(updates(standIn).last)?["keywords"] as? [String] == ["Quill", "Åsa Lindqvist"])
        standIn.change { $0.instead = { $0.path == DictationServerStandIn.livePath ? .hangUp : nil } }
        standIn.cut()
        #expect(await setup.manager.stopRecording() == "whole recording")
        let sent = try #require(setup.recordings.last).body
        #expect(sent.range(of: Data("Åsa Lindqvist".utf8)) != nil)
        #expect(sent.range(of: Data("a<b".utf8)) == nil)
    }

    /// Found out by the take itself: the same take goes on without them, with live text.
    @Test func aServerThatRefusesKeywordsStillTakesTheTake() async throws {
        let standIn = try await DictationServerStandIn.start(.init(refusesKeywords: true))
        defer { standIn.stop() }
        let setup = try await Setup(standIn, checked: false, words: ["Quill"])
        try await setup.start()
        #expect(await setup.hears("hello"))
        #expect(await setup.manager.stopRecording() == "hello world")
        #expect(setup.offline.sampleCounts.isEmpty)
        #expect(setup.manager.captureFailure == nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { setup.store.status == .works && setup.store.refusesKeywords })

        // Known now, the next take sends none.
        let before = updates(standIn).count
        try await setup.start()
        #expect(await setup.hears("hello"))
        #expect(updates(standIn).dropFirst(before).allSatisfy { transcription($0)?["keywords"] == nil })
        #expect(updates(standIn).count == before + 1)
        await setup.manager.cancelRecording()

        standIn.change { $0.refusesKeywords = false }
        await setup.store.check()
        #expect(!setup.store.refusesKeywords)
    }

    /// On a slow link the refusal comes once sound went out: none of it is lost. The package asks for
    /// two sample rates before it gives up, so the refusal is there after two answers.
    @Test func aLateRefusalOfKeywordsKeepsTheSound() async throws {
        let standIn = try await DictationServerStandIn.start(.init(refusesKeywords: true, answersAfter: 0.7))
        defer { standIn.stop() }
        let setup = try await Setup(standIn, checked: false, words: ["Quill"])
        try await setup.start()
        setup.microphones.last?.push()
        #expect(await setup.hears("hello"))
        #expect(await setup.manager.stopRecording() == "hello world")
        #expect(setup.recordings.isEmpty)
        #expect(setup.offline.sampleCounts.isEmpty)
        #expect(setup.store.refusesKeywords)
        let sent = standIn.events.compactMap { $0["audio"] as? String }.compactMap { Data(base64Encoded: $0)?.count }
        #expect(sent.reduce(0, +) >= 48_000, "a second of 24 kHz PCM16, which a server gets that confirms no other rate")
    }

    /// The first session on such a link was not taken yet when the take began.
    @Test func aSlowServerWorks() async throws {
        let standIn = try await DictationServerStandIn.start(.init(answersAfter: 0.7))
        defer { standIn.stop() }
        let store = makeDictationServerStore()
        try store.save(standIn.entry)
        await store.check()
        #expect(store.status == .works)
    }

    @Test func aRecordingRefusedForItsKeywordsIsSentAgainWithoutThem() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn, words: ["Quill"])
        try await setup.start()
        #expect(await setup.hears("hello"))
        standIn.change {
            $0.refusesKeywords = true
            $0.instead = { $0.path == DictationServerStandIn.livePath ? .hangUp : nil }
        }
        standIn.cut()
        #expect(await setup.manager.stopRecording() == "whole recording")
        // The live session may have tried recordings of its own before it gave up.
        let keywords = setup.recordings.map { $0.body.range(of: Data("keywords[]".utf8)) != nil }
        #expect(keywords.contains(true))
        #expect(keywords.last == false)
        #expect(setup.store.recordingProblem == nil)
        #expect(setup.offline.sampleCounts.isEmpty)
    }

    @Test func aTakeStreamsWithNoWordsAndNoLanguage() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        try await setup.start()
        #expect(setup.manager.activeEngine == .customServer)
        #expect(setup.manager.routeIndicator == .customServer)
        #expect(await setup.hears("hello"))
        #expect(setup.manager.currentTranscriptVolatileSuffixLength == 5, "a running phrase can still change")
        #expect(await setup.manager.stopRecording() == "hello world")

        #expect(transcription(updates(standIn).last)?.isEmpty == true, "no model, words or language")
        #expect(standIn.requests.allSatisfy { $0.key == "Bearer \(DictationServerStandIn.key)" && $0.headers["cookie"] == nil })
        #expect(setup.recordings.isEmpty)
        #expect(setup.offline.sampleCounts.isEmpty)
        #expect(setup.manager.captureFailure == nil)
    }

    /// A pause ends a phrase: its text is settled while the next one still runs.
    @Test func aFinishedPhraseIsSettledAndTheRunningOneIsNot() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let provider = MockVoiceProvider(id: .dictationServer, engine: .customServer)
        let session = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in session }
        let setup = try await Setup(standIn, provider: provider)
        try await setup.start()
        session.yieldEvent(.replaceFinalTranscript("One two.", snap: true, committedText: "One two.", activeText: ""))
        #expect(await setup.hears("One two."))
        #expect(setup.manager.currentTranscriptVolatileSuffixLength == 0)
        session.yieldEvent(.replaceFinalTranscript("One two. Three", committedText: "One two.", activeText: "Three"))
        #expect(await setup.hears("One two. Three"))
        #expect(setup.manager.currentTranscriptVolatileSuffixLength == 5)
        await setup.manager.cancelRecording()
    }

    @Test func theFirstTakeAsksNamingTheHostAndNotNowSendsNothing() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        let asked = standIn.requests.count
        setup.system.allowServerDictationResult = false
        await #expect(throws: CancellationError.self) { try await setup.start() }
        let request = try #require(setup.system.allowServerDictationRequests.first)
        #expect(request.recipient.name == "127.0.0.1")
        #expect(request.recipient.kind == .dictationServer)
        #expect(request.serverId == DictationServer.consentScope)
        #expect(AISharingConsentSheetViewController.Copy.title(for: request.recipient).contains("127.0.0.1"))
        #expect(setup.microphones.isEmpty)
        #expect(standIn.requests.count == asked)
        #expect(setup.manager.state == .idle)
    }

    /// Another window saves another server while the sheet is up: the yes was not for that one.
    @Test func anAnswerForAnotherServerStartsNothing() async throws {
        let standIn = try await DictationServerStandIn.start()
        let other = try await DictationServerStandIn.start()
        defer { standIn.stop(); other.stop() }
        let setup = try await Setup(standIn)
        setup.system.onAllowServerDictation = { try? setup.store.save(other.entry) }
        try? await setup.start()
        #expect(setup.manager.state == .idle)
        #expect(setup.microphones.isEmpty)
        #expect(other.events.allSatisfy { $0["type"] as? String == "session.update" }, "its check at most")
    }

    /// Nothing transcribed what came after the live text: the words stay, and the person hears that
    /// some may be missing, however the take ended. Nobody took over.
    @Test(arguments: [TelemetryTag.StopPath.stop, .interruption])
    func wordsThatNothingTranscribedAreSaidToBeMissing(path: TelemetryTag.StopPath) async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn, offline: .failure(TestVoiceError("no speech assets")))
        try await setup.start()
        #expect(await setup.hears("hello"))
        standIn.change { $0.instead = { _ in .answer(.refusal(401, "Key removed.", code: "invalid_api_key")) } }
        standIn.cut()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { setup.store.status == .failed(.keyRefused) })
        setup.microphones.last?.push()
        #expect(await setup.manager.stopRecording(path: path) == "hello")
        #expect(setup.offline.sampleCounts.count == 1)
        let notice = try #require(setup.manager.captureFailure)
        #expect(notice.message == VoiceInputManager.incompleteTakeMessage)
        #expect(notice.kind == .stopped)

        // The refused key is still to be told, by the next take, which this device really takes.
        try await setup.start()
        await setup.manager.stopRecording()
        #expect(setup.manager.captureFailure?.message.contains("refused the key") == true)
        #expect(setup.manager.captureFailure?.message.contains("took over") == true)
        #expect(setup.manager.captureFailure?.summary == "Dictation server: Key Refused")
    }

    /// The package keeps 30 minutes of sound: past that, its transcript can hold less than the live
    /// text did. The longer one stays, and the person hears that the end may be missing.
    @Test(arguments: [("One two three four", "One two"), ("One two", "One two three four")])
    func aRecordingThatWasCutNeverShortensTheText(live: String, final: String) async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let provider = MockVoiceProvider(id: .dictationServer, engine: .customServer)
        let session = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in session }
        let setup = try await Setup(standIn, provider: provider)
        try await setup.start()
        session.yieldEvent(.replaceFinalTranscript(live, snap: true, committedText: live, activeText: ""))
        #expect(await setup.hears(live))
        session.stopHandler = {
            setup.store.noteRecordingPass(cut: true, heard: true)
            session.finalPassReport = .init(result: .failed, fallback: .appleOffline)
            session.yieldEvent(.replaceFinalTranscript(final, snap: true, committedText: final, activeText: ""))
            session.finishEvents()
        }
        #expect(await setup.manager.stopRecording() == "One two three four")
        #expect(setup.manager.captureFailure?.message == VoiceInputManager.incompleteTakeMessage)
    }

    @Test func silenceMissesNoWords() {
        let store = makeDictationServerStore()
        store.beginTake(chosen: true)
        #expect(store.takeMissesWords(keptLiveText: true, text: ""), "no pass worked")
        store.noteRecordingPass(cut: false, heard: false)
        #expect(!store.takeMissesWords(keptLiveText: true, text: ""))
        #expect(store.takeMissesWords(keptLiveText: true, text: "hello"), "the pass did not hear what was said")
        #expect(!store.takeMissesWords(keptLiveText: false, text: "hello"))
    }

    @Test func outOfReachStartsOnDeviceSilentlyAndAsksAgainMeanwhile() async throws {
        let standIn = try await DictationServerStandIn.start(.init(instead: { _ in .hangUp }))
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        #expect(setup.store.status == .failed(.unreachable))
        standIn.change { $0.instead = { _ in nil } }

        try await setup.start()
        #expect(setup.manager.activeEngine == .classicDictation)
        #expect(setup.manager.routeIndicator == .onDevice)
        #expect(setup.system.allowServerDictationRequests.isEmpty)
        await setup.manager.stopRecording()
        #expect(setup.manager.captureFailure == nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { setup.store.status == .works })
        try await setup.start()
        #expect(setup.manager.activeEngine == .customServer, "the next take goes to the server")
        await setup.manager.cancelRecording()
    }

    @Test func aFailureBeforeTheMicrophoneStartsTheTakeOnDevice() async throws {
        let standIn = try await DictationServerStandIn.start(.init(instead: { _ in .hangUp }))
        defer { standIn.stop() }
        let provider = MockVoiceProvider(id: .dictationServer, engine: .customServer)
        provider.makeSessionHandler = { _, _ in
            let session = MockVoiceSession()
            session.startError = TranscriptionServerError.unreachable("made up")
            return session
        }
        let setup = try await Setup(standIn, provider: provider, checked: false)
        try await setup.start()
        #expect(provider.makeSessionCallCount == 1)
        #expect(setup.apple.makeSessionCallCount == 1)
        #expect(setup.manager.state == .recording)
        #expect(setup.manager.activeEngine == .classicDictation)
        #expect(setup.manager.activeLanguageLabel == "DE")
        #expect(setup.manager.captureFailure == nil)
        #expect(!setup.store.takesDictation)
        await setup.manager.cancelRecording()
    }

    /// A dead microphone is not the server's failure: the built-in one is tried for the same engine.
    @Test func aMicrophoneFailureStaysWithTheServer() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let provider = MockVoiceProvider(id: .dictationServer, engine: .customServer)
        var starts = 0
        provider.makeSessionHandler = { _, _ in
            starts += 1
            let session = MockVoiceSession()
            if starts == 1 { session.startError = VoiceInputError.audioCaptureUnavailable }
            return session
        }
        let setup = try await Setup(standIn, provider: provider)
        try await setup.start()
        #expect(setup.manager.activeEngine == .customServer)
        #expect(provider.prepareSessionCallCount == 2)
        #expect(setup.apple.makeSessionCallCount == 0)
        #expect(setup.store.status == .works)
        await setup.manager.cancelRecording()
    }

    /// The first missing model: the live session's. Found out during the take, it is told once at
    /// its end; known from then on, the next take starts on this device without telling it again.
    @Test func aMissingLiveModelDictatesOnDeviceAndSaysSoOnce() async throws {
        let standIn = try await DictationServerStandIn.start(.init(needsModel: true, recordingNeedsModel: true))
        defer { standIn.stop() }
        let setup = try await Setup(standIn, checked: false)
        try await setup.start()
        let microphone = try #require(setup.microphones.last)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { setup.store.status == .failed(.needsModel) })
        #expect(setup.manager.state == .recording, "recording goes on")
        #expect(microphone.isRunning)
        microphone.push()
        #expect(await setup.manager.stopRecording() == "kept words")
        #expect(setup.offline.sampleCounts == [16_000], "all of the take, before and after the refusal")
        let notice = try #require(setup.manager.captureFailure)
        #expect(notice.kind == .dictationServer)
        #expect(notice.message.contains("127.0.0.1 needs a model. Choose one under Model."))

        try await setup.start()
        #expect(setup.manager.activeEngine == .classicDictation)
        await setup.manager.stopRecording()
        #expect(setup.manager.captureFailure == nil)
    }

    /// A check found it before any take: the first take still says why it ran on this device.
    @Test func aRefusedKeyFoundByACheckIsToldByTheFirstTake() async throws {
        let standIn = try await DictationServerStandIn.start(.init(instead: { _ in
            .answer(.refusal(401, "Incorrect API key provided.", code: "invalid_api_key"))
        }))
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        try await setup.start()
        #expect(setup.manager.activeEngine == .classicDictation)
        await setup.manager.stopRecording()
        #expect(setup.manager.captureFailure?.message.contains("refused the key") == true)
        #expect(setup.manager.captureFailure?.messageWithWay.contains("Dictation Server") == true)
    }

    /// The second missing model: only the whole recording's. Live text works until it is lost, the
    /// server refuses the recording, this device transcribes it, and the person learns why.
    @Test func aMissingRecordingModelIsToldAlthoughThisDeviceSucceeds() async throws {
        let standIn = try await DictationServerStandIn.start(.init(needsModel: true, recordingNeedsModel: true))
        defer { standIn.stop() }
        let setup = try await Setup(standIn, model: "made-up-live")
        #expect(setup.store.status == .works)
        try await setup.start()
        #expect(await setup.hears("hello"))
        standIn.change { $0.instead = { $0.path == DictationServerStandIn.livePath ? .hangUp : nil } }
        standIn.cut()
        #expect(await setup.manager.stopRecording() == "kept words")
        #expect(!setup.recordings.isEmpty)
        #expect(setup.store.recordingProblem == .needsModel)
        let notice = try #require(setup.manager.captureFailure)
        #expect(notice.kind == .dictationServer)
        #expect(notice.message.contains("Model for Whole Recordings"))

        // With one chosen, the server takes the recording.
        standIn.change { $0.instead = { _ in nil } }
        setup.store.setRecordingModel("made-up-whole")
        #expect(setup.store.recordingProblem == nil)
        await setup.store.check()
        try await setup.start()
        #expect(await setup.hears("hello"))
        standIn.change { $0.instead = { $0.path == DictationServerStandIn.livePath ? .hangUp : nil } }
        standIn.cut()
        #expect(await setup.manager.stopRecording() == "whole recording")
        let sent = try #require(setup.recordings.last)
        #expect(sent.key == "Bearer \(DictationServerStandIn.key)")
        #expect(sent.body.range(of: Data("made-up-whole".utf8)) != nil)
        #expect(sent.body.range(of: Data("made-up-live".utf8)) == nil)
        #expect(setup.manager.captureFailure == nil)
        #expect(setup.offline.sampleCounts.count == 1)
    }

    /// The server goes for good mid-take, and nobody taps anything but Stop.
    @Test func aServerThatRefusesMidTakeLeavesTheRecordingRunning() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        try await setup.start()
        #expect(await setup.hears("hello"))
        standIn.change { $0.instead = { _ in .answer(.refusal(401, "Key removed.", code: "invalid_api_key")) } }
        standIn.cut()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { setup.store.status == .failed(.keyRefused) })
        let microphone = try #require(setup.microphones.last)
        #expect(setup.manager.state == .recording)
        #expect(microphone.isRunning)
        #expect(setup.manager.currentTranscript == "hello", "what was heard stays")
        microphone.push()
        #expect(await setup.manager.stopRecording() == "kept words")
        #expect(setup.offline.sampleCounts == [16_000])
        #expect(setup.manager.captureFailure?.message.contains("refused the key") == true)
    }

    /// The paired server's Dictation Dictionary serves the device's own pass and goes nowhere else.
    @Test func aSetServerLeavesTheOtherEnginesAlone() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        let asked = standIn.requests.count
        let server = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [setup.apple, server]),
            systemAccess: MockVoiceInputSystemAccess(),
            dictationServer: setup.store,
            words: setup.words
        )
        setup.words.add(["Quill"])
        let connection = ServerConnection()
        connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        manager.setServerCredentials(ServerCredentials(
            host: "localhost", port: 7749, token: "test-token", name: "test", scheme: .http
        ))
        manager.setServerConnection(connection)
        for (mode, engine) in [
            (AppPreferences.Voice.EngineMode.remote, VoiceInputManager.TranscriptionEngine.serverDictation),
            (.onDevice, .classicDictation),
        ] {
            manager.setEngineSelection(.init(mode: mode))
            try await manager.startRecording(source: "test")
            #expect(manager.activeEngine == engine)
            let phrases = (mode == .remote ? server : setup.apple).lastRequest?.vocabulary.phrases
            #expect(phrases == (mode == .remote ? [] : ["Quill"]), "a paired server never gets Words")
            await manager.stopRecording()
            #expect(manager.captureFailure == nil)
        }
        #expect(standIn.requests.count == asked)
    }

    @Test func aRemoteTakeKeepsItsPhrasesOnThisDevice() async throws {
        let standIn = try await DictationServerStandIn.start()
        defer { standIn.stop() }
        let setup = try await Setup(standIn)
        let provider = DictationServerProvider(
            store: setup.store, audioSourceFactory: { ServerTestMicrophone(initialSeconds: 0.5) }, offlineFallback: setup.offline
        )
        var request = DictationTakeRequest(locale: Locale(identifier: "de-DE"))
        request.vocabulary = DictationVocabulary(phrases: ["Quill"])
        let session = try provider.makeSession(
            request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
        )
        _ = try await session.start()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            standIn.events.contains { $0["type"] as? String == "input_audio_buffer.append" }
        })
        standIn.change { $0.instead = { _ in .answer(.refusal(401, "Key removed.")) } }
        standIn.cut()
        await session.stop()
        #expect(setup.offline.phrases == [["Quill"]])
        #expect(standIn.events.allSatisfy { !"\($0)".contains("Quill") })
        #expect(standIn.requests.allSatisfy { $0.body.range(of: Data("Quill".utf8)) == nil })
    }
}
