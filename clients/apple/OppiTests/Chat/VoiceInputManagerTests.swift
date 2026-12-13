import AVFoundation
import Foundation
import Speech
import SwiftUI
import Testing
import Vision
@testable import Oppi

enum TestCaptureFailureKind: CaseIterable, Sendable {
    case overflow, analyzer, transport, converterFlush, converterStatus

    var messageFragment: String { "Dictation couldn’t continue" }

    @MainActor
    func finish(_ session: MockVoiceSession) async throws {
        switch self {
        case .overflow:
            session.finishEvents(throwing: DictationAudioCapture.captureOverflowError)
        case .analyzer:
            session.finishEvents(throwing: TestVoiceError("Analyzer failed"))
        case .transport:
            session.finishEvents(throwing: URLError(.networkConnectionLost))
        case .converterFlush, .converterStatus:
            let format = try #require(AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false
            ))
            let converter = try #require(TestFailingFlushConverter(from: format, to: format))
            converter.reportsNSError = self == .converterFlush
            let events = AsyncThrowingStream<VoiceSessionEvent, Error>.makeStream()
            let inputs = AnalyzerInputBuffer(events: events.continuation)
            DictationPCMFeed(
                converter: DictationAudioConverter(converter: converter),
                sink: AnalyzerInputSink(inputBuilder: inputs),
                level: .native
            ).flush()
            #expect(converter.flushCallCount == 1)
            // Mirror a completed analyzer. Flush must have failed this stream
            // before successful finalization can close it.
            inputs.finish()
            events.continuation.finish()
            do {
                for try await _ in events.stream {}
                session.finishEvents()
            } catch {
                session.finishEvents(throwing: error)
            }
        }
    }
}

/// What ends a take without the person's Stop, in
/// `interruptedTakeStaysInTheComposerAndTheNextTakeAppends`.
enum TestDictationInterruption: CaseIterable, Sendable {
    /// A call, Siri or another app took the audio session.
    case audioSession
    /// The server's dictation connection dropped.
    case backendDrop
}

/// Tests for VoiceInputManager state machine correctness.
///
/// These tests verify the state guards that prevent overlapping operations —
/// the suspected cause of crashes when tapping the mic button rapidly.
/// Speech framework calls are not exercised (no mic/NE in simulator).
@Suite("VoiceInputManager")
@MainActor
struct VoiceInputManagerTests {

    @Test func composerMicRetriesImmediatelyAfterAudioActivationFailure() async throws {
        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.activateAudioSessionError = TestVoiceError("Audio activation failed")
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        var prefix: String?
        var suppressed = false
        var focus = 0
        func tapMic() async throws {
            try await ComposerShared.startVoiceInput(
                manager: manager,
                keyboardLanguage: "en-US",
                owner: .inlineComposer,
                baseText: "Keep draft",
                setTextBeforeRecording: { prefix = $0 },
                setSuppressKeyboard: { suppressed = $0 },
                getFocusRequestID: { focus },
                setFocusRequestID: { focus = $0 }
            )
        }

        await #expect(throws: TestVoiceError.self) { try await tapMic() }
        #expect(manager.state == .error("Audio activation failed"))
        #expect(!manager._testOperationInFlight)
        #expect(prefix == nil)
        #expect(!suppressed)
        #expect(session.startCallCount == 0)

        systemAccess.activateAudioSessionError = nil
        try await tapMic()
        #expect(manager.state == .recording)
        #expect(manager.isActiveRecordingSource("inline_mic_tap"))
        #expect(systemAccess.activateAudioSessionCallCount == 2)
        #expect(session.startCallCount == 1)
        #expect(prefix == "Keep draft ")
        #expect(suppressed)
        #expect(focus == 2)
        await manager.cancelRecording()
    }

    // MARK: - Initial State

    @Test func productionSurfacesShareOneCaptureOwner() {
        #expect(VoiceInputManager.shared === VoiceInputManager.shared)
        #expect(VoiceInputManager() !== VoiceInputManager.shared)
    }

    @Test func initialState() {
        let manager = VoiceInputManager()
        #expect(manager.state == .idle)
        #expect(!manager.isRecording)
        #expect(!manager.isProcessing)
        #expect(!manager.isPreparing)
        #expect(manager.currentTranscript.isEmpty)
        #expect(manager.voiceSpectrum == .zero)
    }

    // MARK: - State Guards

    @Test func startRecordingRejectsActiveStateWithExplicitError() async {
        let manager = VoiceInputManager()
        for state: VoiceInputManager.State in [.preparingModel, .recording, .processing] {
            manager._testState = state
            await #expect(throws: VoiceInputError.self) { try await manager.startRecording() }
            #expect(manager.state == state)
        }
    }

    @Test func startRecordingRejectsWhenOperationInFlight() async throws {
        let manager = VoiceInputManager()

        // State is idle but operation lock is held
        manager._testOperationInFlight = true
        await #expect(throws: VoiceInputError.self) { try await manager.startRecording() }
        #expect(manager.state == .idle, "Should not proceed when operation is in flight")
    }

    @Test func stopRecordingRejectsNonRecordingState() async {
        let manager = VoiceInputManager()

        // From idle
        await manager.stopRecording()
        #expect(manager.state == .idle)

        // From preparing
        manager._testState = .preparingModel
        await manager.stopRecording()
        #expect(manager.state == .preparingModel)

        // From processing
        manager._testState = .processing
        await manager.stopRecording()
        #expect(manager.state == .processing)
    }

    @Test func stopRecordingRejectsWhenOperationInFlight() async {
        let manager = VoiceInputManager()
        manager._testState = .recording
        manager._testOperationInFlight = true

        await manager.stopRecording()
        // Should remain recording — stop was rejected
        #expect(manager.state == .recording)
    }

    @Test func cancelRecordingOnlyFromRecordingOrPreparing() async {
        let manager = VoiceInputManager()

        // From idle — rejected
        await manager.cancelRecording()
        #expect(manager.state == .idle)

        // From preparing — accepted
        manager._testState = .preparingModel
        await manager.cancelRecording()
        #expect(manager.state == .idle, "Cancel should reset to idle from preparing")

        // From recording — accepted
        manager._testState = .recording
        await manager.cancelRecording()
        #expect(manager.state == .idle, "Cancel should reset to idle from recording")
    }

    @Test func cancelClearsTranscript() async {
        let manager = VoiceInputManager()
        manager._testState = .recording

        await manager.cancelRecording()
        #expect(manager.finalizedTranscript.isEmpty)
        #expect(manager.volatileTranscript.isEmpty)
        #expect(manager.currentTranscript.isEmpty)
    }

    @Test func cancelResetsOperationLock() async {
        let manager = VoiceInputManager()
        manager._testState = .recording
        manager._testOperationInFlight = true

        await manager.cancelRecording()
        #expect(!manager._testOperationInFlight, "Cancel must clear operation lock")
        #expect(manager.state == .idle)
    }

    // MARK: - Computed Properties

    @Test func isRecordingOnlyInRecordingState() {
        let manager = VoiceInputManager()

        manager._testState = .idle
        #expect(!manager.isRecording)

        manager._testState = .preparingModel
        #expect(!manager.isRecording)

        manager._testState = .recording
        #expect(manager.isRecording)

        manager._testState = .processing
        #expect(!manager.isRecording)

        manager._testState = .error("x")
        #expect(!manager.isRecording)
    }

    @Test func isProcessingOnlyInProcessingState() {
        let manager = VoiceInputManager()

        manager._testState = .idle
        #expect(!manager.isProcessing)

        manager._testState = .processing
        #expect(manager.isProcessing)

        manager._testState = .recording
        #expect(!manager.isProcessing)
    }

    @Test func isPreparingOnlyInPreparingState() {
        let manager = VoiceInputManager()

        manager._testState = .idle
        #expect(!manager.isPreparing)

        manager._testState = .preparingModel
        #expect(manager.isPreparing)

        manager._testState = .recording
        #expect(!manager.isPreparing)
    }

    // MARK: - Prewarm

    @Test func composerRefreshDoesNotInvalidateOnDevicePreparation() {
        let manager = VoiceInputManager()
        manager._testModelReady = true
        manager.loadPreferences()
        #expect(manager._testModelReady, "Reloading unchanged preferences must keep preparation warm")
        manager.setServerCredentials(ServerCredentials(host: "example.test", port: 443, token: "test", name: "test"))
        #expect(manager._testModelReady, "Server credentials do not affect Apple model or format")
    }

    @Test func subsequentComposerActivationUsesWarmTelemetryAndStillConfiguresCurrentRoute() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        var resolutions = 0
        var modelPreparations = 0
        let apple = AppleOnDeviceVoiceProvider(engine: .modernSpeech, resolveLocale: { _, locale in
            resolutions += 1
            return locale
        }, prepareModel: { _, _ in modelPreparations += 1; return nil })
        let provider = CachedAppleTestProvider(apple: apple)
        let access = MockVoiceInputSystemAccess()
        let playback = MockVoicePlaybackInterrupter()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(isAvailable: { _, _ in true }),
            systemAccess: access
        )
        manager.setPlaybackInterrupter(playback)
        let capture = TelemetryCapture()
        let credentials = ServerCredentials(host: "example.test", port: 443, token: "test", name: "test")
        try await capture.run {
            for take in 0..<2 {
                manager.loadPreferences()
                _ = manager.activateConversationComposer(
                    serverId: "server", sessionId: "session", credentials: credentials, connection: nil
                )
                playback.isPlaybackActiveForCapture = take == 1
                try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
                #expect(manager.isRecording)
                #expect(access.lastInAppPlaybackActive == (take == 1))
                #expect(manager.captureFailure == nil)
                await manager.cancelRecording()
            }
        }
        // One setup event per take, with the per-phase breakdown inside it.
        let setups = capture.events(named: "app.dictation_setup")
        #expect(resolutions == 1 && modelPreparations == 1)
        #expect(setups.map { $0.tags?["model_path"] } == ["cold", "warm_cache"])
        #expect(setups.allSatisfy { $0.tags?["stt_provider"] == "apple_modern_speech" })
        #expect(setups.allSatisfy { $0.fields["audio_session_ms"] != nil })
        #expect(access.activateAudioSessionCallCount == 2)
        #expect(access.activateBuiltInAudioSessionCallCount == 0)
        let paths = setups.compactMap { $0.tags?["model_path"] }
        print("Activation evidence: paths=\(paths) locale_resolutions=\(resolutions) model_preparations=\(modelPreparations) current_route_activations=\(access.activateAudioSessionCallCount)")
    }

    @Test(arguments: [true, false])
    func audioStartSplitIsEmittedOnlyWhenProviderMeasuresIt(measured: Bool) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.startTimings = VoiceSessionStartTimings(
            analyzerStartMs: 11, audioStartMs: 42,
            routeSettleMs: measured ? 12 : nil,
            retryMs: measured ? 8 : nil,
            engineStartMs: measured ? 7 : nil,
            firstAudioWaitMs: measured ? 15 : nil
        )
        // The mock reports fixed phase values; the sleep makes the real total
        // longer than the audio start it contains.
        session.startHandler = { try? await Task.sleep(for: .milliseconds(40)) }
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(isAvailable: { _, _ in true }),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            await manager.cancelRecording()
        }

        // One setup event per take; existing phases keep their values.
        let setups = capture.events(named: "app.dictation_setup")
        #expect(setups.count == 1)
        let fields = try #require(setups.first?.fields)
        #expect(fields["analyzer_start_ms"] == 11)
        #expect(fields["audio_start_ms"] == 42)
        let total = try #require(fields["total_ms"])
        #expect(total >= 40)
        if measured {
            let routeSettle = try #require(fields["route_settle_ms"])
            let retry = try #require(fields["retry_ms"])
            let engine = try #require(fields["engine_start_ms"])
            let wait = try #require(fields["first_audio_wait_ms"])
            #expect(routeSettle == 12 && retry == 8 && engine == 7 && wait == 15)
            #expect(engine <= total && wait <= total)
            #expect(routeSettle + retry + engine + wait == fields["audio_start_ms"])
        } else {
            #expect(fields["route_settle_ms"] == nil)
            #expect(fields["retry_ms"] == nil)
            #expect(fields["engine_start_ms"] == nil)
            #expect(fields["first_audio_wait_ms"] == nil)
        }
    }

    @Test func routeTransitionAnalyzerBackpressureRecoversWithoutDiscardingTake() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = BufferedAnalyzerTestSession()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(isAvailable: { _, _ in true }),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var failures = 0
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test", onInterrupted: { _ in failures += 1 })
        // The consumer pauses across both sides of a route rebuild. More than
        // eight tap buffers remain ordered in the SAME live analyzer queue.
        try session.enqueueBuffers(96)
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true, routeInputChanged: true
        )
        #expect(session.rebuilds == 1)
        #expect(manager.isRecording && manager.captureFailure == nil && failures == 0)
        var iterator = session.inputs.makeAsyncIterator()
        for _ in 0..<96 { #expect(await iterator.next() != nil) }
        try session.enqueueBuffers(1)
        #expect(await iterator.next() != nil)
        await manager.stopRecording()
        #expect(manager.state == .idle && manager.captureFailure == nil && failures == 0)
    }

    @Test func sustainedAnalyzerBackpressureFailsManagerWithNeutralNotice() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = BufferedAnalyzerTestSession()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(isAvailable: { _, _ in true }),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var kept: String?
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test", onInterrupted: { kept = $0 })
        session.eventContinuation.yield(.partialTranscript("words before the stall"))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "words before the stall" })
        try session.enqueueBuffers(422)
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        #expect(kept == "words before the stall", "Lost audio ends the take; the words heard before it stay")
        let failure = try #require(manager.captureFailure)
        #expect(failure.message.contains("Dictation couldn’t continue"))
        #expect(!failure.message.lowercased().contains("overflow"))
        #expect(!failure.message.lowercased().contains("buffer"))
        #expect(await manager.stopRecording().isEmpty)
    }

    @Test func prewarmGuardsWhenAlreadyReady() async {
        let manager = VoiceInputManager()
        manager._testModelReady = true

        // Should no-op (model already ready)
        await manager.prewarm()
        // No crash = success
    }

    @Test func prewarmGuardsWhenNotIdle() async {
        let manager = VoiceInputManager()
        manager._testState = .recording

        // Should no-op (not idle)
        await manager.prewarm()
        #expect(!manager._testModelReady, "Prewarm should not proceed when not idle")
    }

    @Test func prewarmRemoteModeDoesNotCrash() async {
        let manager = VoiceInputManager()
        manager.setEngineSelection(.init(mode: .remote))

        await manager.prewarm(source: "test")
        #expect(manager.state == .idle)
    }

    // MARK: - Rapid Tap Simulation

    /// Simulates the button action pattern from the composer bar without
    /// actually calling Speech APIs (which crash in simulator).
    /// Verifies the state machine + operation lock prevent double-entry.
    @Test func rapidTapButtonActionPattern() async {
        let manager = VoiceInputManager()
        var startAttempts = 0
        var stopAttempts = 0
        var noopAttempts = 0

        // Simulate 5 rapid taps using the same dispatch logic as the button
        for _ in 0..<5 {
            let isRecording = manager.isRecording
            if isRecording {
                stopAttempts += 1
            } else if manager.state == .idle {
                startAttempts += 1
                // Simulate what startRecording does: grab the lock and change state
                manager._testOperationInFlight = true
                manager._testState = .preparingModel
            } else {
                noopAttempts += 1
            }
        }

        // First tap claims state. All subsequent taps are no-ops.
        #expect(startAttempts == 1, "Only first tap should attempt start")
        #expect(stopAttempts == 0, "No stops — never reached .recording")
        #expect(noopAttempts == 4, "All other taps should be no-ops")
    }

    /// Simulates a start -> stop -> start cycle via the state machine.
    /// Verifies the operation lock prevents overlap.
    @Test func startStopStartCycleStateMachine() async {
        let manager = VoiceInputManager()

        // Tap 1: start -> preparing
        #expect(manager.state == .idle)
        #expect(!manager._testOperationInFlight)
        manager._testOperationInFlight = true
        manager._testState = .preparingModel

        // Tap 2 during preparing: should be no-op
        #expect(!manager.isRecording)
        #expect(manager.state != .idle)

        // Setup completes -> recording
        manager._testState = .recording
        manager._testOperationInFlight = false

        // Tap 3: stop
        #expect(manager.isRecording)
        manager._testOperationInFlight = true
        manager._testState = .processing

        // Tap 4 during processing: should be no-op
        #expect(!manager.isRecording)
        #expect(manager.state != .idle)

        // Stop completes -> idle
        manager._testState = .idle
        manager._testOperationInFlight = false

        // Tap 5: can start again
        #expect(manager.state == .idle)
        #expect(!manager._testOperationInFlight)
    }

    /// Verifies that the operation lock alone prevents re-entry
    /// even if state is technically .idle (belt + suspenders).
    @Test func operationLockPreventsReentryAtIdleState() async throws {
        let manager = VoiceInputManager()
        #expect(manager.state == .idle)

        // Lock is held (e.g., stop just completed but defer hasn't cleared it)
        manager._testOperationInFlight = true

        // State is idle but lock prevents start, explicitly rather than silently.
        await #expect(throws: VoiceInputError.self) { try await manager.startRecording() }
        // Should still be idle — start was rejected
        #expect(manager.state == .idle)
    }

    @Test func errorRetryDoesNotBypassOperationLock() async {
        let manager = VoiceInputManager()
        manager._testState = .error("test error")
        manager._testOperationInFlight = true
        await #expect(throws: VoiceInputError.self) { try await manager.startRecording() }
        #expect(manager.state == .error("test error"))
        #expect(manager._testOperationInFlight)
    }

    // MARK: - State Transitions

    @Test func stateEquality() {
        #expect(VoiceInputManager.State.idle == .idle)
        #expect(VoiceInputManager.State.recording == .recording)
        #expect(VoiceInputManager.State.error("a") == .error("a"))
        #expect(VoiceInputManager.State.error("a") != .error("b"))
        #expect(VoiceInputManager.State.idle != .recording)
    }

    // MARK: - Locale Resolution

    @Test func resolvedLocaleWithChineseKeyboard() {
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: "zh-Hans")
        #expect(locale.language.languageCode?.identifier == "zh")
    }

    @Test func resolvedLocaleWithEnglishKeyboard() {
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: "en-US")
        #expect(locale.language.languageCode?.identifier == "en")
    }

    @Test func resolvedLocaleWithJapaneseKeyboard() {
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: "ja-JP")
        #expect(locale.language.languageCode?.identifier == "ja")
    }

    @Test func resolvedLocaleWithNilUsesPersistedLanguage() {
        // Save a persisted language, then resolve with nil keyboard
        AppPreferences.Keyboard.save("zh-Hans")
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: nil)
        #expect(locale.language.languageCode?.identifier == "zh",
                "Should fall back to persisted keyboard language")

        // Clean up
        UserDefaults.standard.removeObject(
            forKey: "\(AppIdentifiers.subsystem).keyboardLanguage")
    }

    @Test func resolvedLocaleIgnoresPseudoKeyboardLanguage() {
        AppPreferences.Keyboard.save("en-US")

        let dictationLocale = VoiceInputManager.resolvedLocale(keyboardLanguage: "dictation")
        #expect(dictationLocale.language.languageCode?.identifier == "en",
                "Dictation pseudo-language should fall back to persisted keyboard")

        let emojiLocale = VoiceInputManager.resolvedLocale(keyboardLanguage: "emoji")
        #expect(emojiLocale.language.languageCode?.identifier == "en",
                "Emoji pseudo-language should fall back to persisted keyboard")

        UserDefaults.standard.removeObject(forKey: "\(AppIdentifiers.subsystem).keyboardLanguage")
    }

    @Test func resolvedLocaleActiveKeyboardTakesPriorityOverPersisted() {
        // Persisted is Chinese, but active keyboard is English
        AppPreferences.Keyboard.save("zh-Hans")
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: "en-US")
        #expect(locale.language.languageCode?.identifier == "en",
                "Active keyboard should take priority over persisted")

        // Clean up
        UserDefaults.standard.removeObject(
            forKey: "\(AppIdentifiers.subsystem).keyboardLanguage")
    }

    @Test func resolvedLocaleWithKoreanKeyboard() {
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: "ko-KR")
        #expect(locale.language.languageCode?.identifier == "ko")
    }

    @Test func preferredEngineUsesClassicDictationForAllLocales() {
        #expect(VoiceInputManager.preferredEngine(for: Locale(identifier: "en-US")) == .classicDictation)
        #expect(VoiceInputManager.preferredEngine(for: Locale(identifier: "zh-Hans")) == .classicDictation)
        #expect(VoiceInputManager.preferredEngine(for: Locale(identifier: "ja-JP")) == .classicDictation)
        #expect(VoiceInputManager.preferredEngine(for: Locale(identifier: "ko-KR")) == .classicDictation)
        #expect(VoiceInputManager.preferredEngine(for: Locale(identifier: "fr-FR")) == .classicDictation)
    }

    // MARK: - Language Label

    @Test func activeLanguageLabelNilWhenIdle() {
        let manager = VoiceInputManager()
        #expect(manager.activeLanguageLabel == nil)
    }

    @Test func languageLabelForCJKLocales() {
        // CJK languages get native script characters
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "zh-Hans")) == "中")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "zh-Hant")) == "中")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "ja-JP")) == "あ")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "ko-KR")) == "한")
    }

    @Test func languageLabelForLatinLocales() {
        // Latin languages get 2-letter uppercase code
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "en-US")) == "EN")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "fr-FR")) == "FR")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "de-DE")) == "DE")
        #expect(VoiceInputManager.languageLabel(for: Locale(identifier: "es-ES")) == "ES")
    }

    // MARK: - AppPreferences.Keyboard Persistence

    private let testKey = "\(AppIdentifiers.subsystem).keyboardLanguage"

    @Test func keyboardLanguageStoreSaveAndRead() {
        // Clean slate
        UserDefaults.standard.removeObject(forKey: testKey)
        #expect(AppPreferences.Keyboard.lastLanguage == nil)

        AppPreferences.Keyboard.save("zh-Hans")
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

        AppPreferences.Keyboard.save("en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")

        // Clean up
        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test func keyboardLanguageStoreIgnoresNil() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("zh-Hans")
        AppPreferences.Keyboard.save(nil)
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans",
                "Saving nil should not clear persisted value")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test func keyboardLanguageStoreIgnoresDuplicate() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("en-US")
        // Saving same value again is a no-op (tested via coverage, not assertion)
        AppPreferences.Keyboard.save("en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test func keyboardLanguageStoreIgnoresPseudoLanguages() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("en-US")

        AppPreferences.Keyboard.save("dictation")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")

        AppPreferences.Keyboard.save("emoji")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test func keyboardLanguageNormalizeRejectsMalformedValues() {
        #expect(AppPreferences.Keyboard.normalize(nil) == nil)
        #expect(AppPreferences.Keyboard.normalize("") == nil)
        #expect(AppPreferences.Keyboard.normalize(" ") == nil)
        #expect(AppPreferences.Keyboard.normalize("1") == nil)
        #expect(AppPreferences.Keyboard.normalize("x") == nil)
        #expect(AppPreferences.Keyboard.normalize("emoji") == nil)
        #expect(AppPreferences.Keyboard.normalize("en-US") == "en-US")
        #expect(AppPreferences.Keyboard.normalize("zh-Hans") == "zh-Hans")
    }

    // MARK: - Full Fallback Chain

    @Test func localeResolutionFallbackChain() {
        UserDefaults.standard.removeObject(forKey: testKey)

        // 1. Active keyboard wins
        AppPreferences.Keyboard.save("zh-Hans")
        let locale1 = VoiceInputManager.resolvedLocale(keyboardLanguage: "en-US")
        #expect(locale1.language.languageCode?.identifier == "en",
                "Active keyboard should beat persisted")

        // 2. No active keyboard -> persisted wins
        let locale2 = VoiceInputManager.resolvedLocale(keyboardLanguage: nil)
        #expect(locale2.language.languageCode?.identifier == "zh",
                "Persisted should be used when no active keyboard")

        // 3. No active keyboard, no persisted -> device locale
        UserDefaults.standard.removeObject(forKey: testKey)
        let locale3 = VoiceInputManager.resolvedLocale(keyboardLanguage: nil)
        #expect(locale3 == Locale.current,
                "Should fall back to device locale")
    }

    // MARK: - Orchestration

    @Test func recordingAudioSessionPolicySupportsBidirectionalBluetoothHFP() {
        #if os(iOS)
        #expect(VoiceInputSystemAccess.recordingCategory == .playAndRecord)
        #expect(AppPreferenceStore.DictationCapture.Mode.raw.sessionMode == .default)
        let options = VoiceInputSystemAccess.recordingCategoryOptions
        #expect(options.contains(.allowBluetoothHFP))
        #expect(options.contains(.mixWithOthers))
        #expect(options.contains(.duckOthers))
        #expect(!options.contains(.allowBluetoothA2DP))
        #expect(!options.contains(.defaultToSpeaker))
        if #available(iOS 26.2, *) {
            #expect(!options.contains(.farFieldInput))
        }
        if #available(iOS 26.0, *) {
            #expect(!options.contains(.bluetoothHighQualityRecording))
        }
        #endif
    }

    @Test func bluetoothRouteLossAbandonsActiveCapture() {
        #if os(iOS)
        #expect(
            VoiceInputManager.shouldAbandonCaptureForRouteChange(
                reason: .oldDeviceUnavailable,
                previousHadBluetooth: true
            )
        )
        #expect(
            !VoiceInputManager.shouldAbandonCaptureForRouteChange(
                reason: .oldDeviceUnavailable,
                previousHadBluetooth: false
            )
        )
        #expect(
            !VoiceInputManager.shouldAbandonCaptureForRouteChange(
                reason: .newDeviceAvailable,
                previousHadBluetooth: true
            )
        )
        #expect(VoiceInputManager.shouldHandleCaptureRouteChange(reason: .oldDeviceUnavailable))
        #expect(VoiceInputManager.shouldHandleCaptureRouteChange(reason: .newDeviceAvailable))
        #expect(VoiceInputManager.shouldHandleCaptureRouteChange(reason: .routeConfigurationChange))
        #expect(!VoiceInputManager.shouldHandleCaptureRouteChange(reason: .categoryChange))
        #expect(VoiceInputManager.shouldRebuildCaptureForRouteChange(
            reason: .routeConfigurationChange,
            routeInputChanged: true
        ))
        #expect(!VoiceInputManager.shouldRebuildCaptureForRouteChange(
            reason: .routeConfigurationChange,
            routeInputChanged: false
        ))
        #expect(!VoiceInputManager.shouldRebuildCaptureForRouteChange(
            reason: .newDeviceAvailable,
            routeInputChanged: false
        ))
        #endif
    }

    @Test func recordingRouteChangeRebuildsCaptureAndKeepsTake() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: access
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        session.yieldEvent(.partialTranscript("keep these words"))
        let received = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.currentTranscript == "keep these words" }
        }
        #expect(received)
        let activationsAtStart = access.activateAudioSessionCallCount
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
            previousHadBluetooth: false
        )
        #expect(manager.state == .recording)
        #expect(session.rebuildAudioCaptureCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(manager.currentTranscript == "keep these words")
        #expect(manager.captureFailure == nil)
        #expect(access.activateBuiltInAudioSessionCallCount == 0)
        #expect(access.activateAudioSessionCallCount == activationsAtStart)
        await manager.cancelRecording()
    }

    @Test func unchangedRouteConfigurationDoesNotRebuildHealthyCapture() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            previousHadBluetooth: false,
            routeInputChanged: false
        )

        #expect(manager.state == .recording)
        #expect(session.rebuildAudioCaptureCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func repeatedHealthyRouteChangesDoNotExhaustDeadPipelineRecovery() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        for reason: AVAudioSession.RouteChangeReason in [
            .newDeviceAvailable, .routeConfigurationChange, .override,
        ] {
            await manager.handleAudioRouteChange(rawReason: reason.rawValue, previousHadBluetooth: false)
        }

        #expect(manager.state == .recording)
        #expect(session.rebuildAudioCaptureCallCount == 3)
        #expect(session.cancelCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func routeNotificationsSerializeCaptureRebuilds() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let firstRebuildEntered = AsyncGate()
        let releaseFirstRebuild = AsyncGate()
        var activeRebuilds = 0
        var maximumActiveRebuilds = 0
        session.rebuildAudioCaptureHandler = {
            activeRebuilds += 1
            maximumActiveRebuilds = max(maximumActiveRebuilds, activeRebuilds)
            if session.rebuildAudioCaptureCallCount == 1 {
                await firstRebuildEntered.open()
                await releaseFirstRebuild.wait()
            }
            activeRebuilds -= 1
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        let first = Task {
            await manager.handleAudioRouteChange(
                rawReason: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
                previousHadBluetooth: false
            )
        }
        await firstRebuildEntered.wait()
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: false
        )
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.override.rawValue,
            previousHadBluetooth: false
        )
        #expect(session.rebuildAudioCaptureCallCount == 1)

        await releaseFirstRebuild.open()
        await first.value
        #expect(await waitForMainActorCondition { session.rebuildAudioCaptureCallCount == 2 })
        #expect(maximumActiveRebuilds == 1)
        #expect(manager.state == .recording)
        await manager.cancelRecording()
    }

    @Test func stopDuringCaptureRebuildCannotPublishADeadRecordingState() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let rebuildEntered = AsyncGate()
        let releaseRebuild = AsyncGate()
        session.rebuildAudioCaptureHandler = {
            await rebuildEntered.open()
            await releaseRebuild.wait()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        let rebuild = Task {
            await manager.handleAudioRouteChange(
                rawReason: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
                previousHadBluetooth: false
            )
        }
        await rebuildEntered.wait()
        let stop = Task { await manager.stopRecording() }
        _ = await stop.value
        await releaseRebuild.open()
        await rebuild.value

        #expect(manager.state == .idle)
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(!manager.ownsCaptureAudioSession)
    }

    @Test func activeTakeRebuildCancellationEndsTheTakeLikeStop() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = CancellationError()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            previousHadBluetooth: true
        )
        // No proven live engine: the take ends, as Stop would, with what it heard.
        #expect(manager.state == .idle)
        #expect(manager.captureFailure != nil)
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(!manager.ownsCaptureAudioSession)
    }

    @Test func bluetoothDisconnectRebuildsThenEndsLikeStopIfCaptureStaysDead() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = VoiceInputError.audioCaptureUnavailable
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        #expect(session.rebuildAudioCaptureCallCount == 1)
        #expect(manager.state == .idle)
        #expect(manager.captureFailure?.message.contains("Bluetooth microphone disconnected") == true)
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
    }

    @Test func stalledCaptureRebuildsWithoutAbandoningTake() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        await manager._testRebuildActiveCapture(trigger: "stall")
        #expect(manager.state == .recording)
        #expect(session.rebuildAudioCaptureCallCount == 1)
        #expect(session.cancelCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func repeatedDeadPipelineEndsTheTakeInsteadOfLeavingRecordingChrome() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        session.rebuildAudioCaptureError = nil
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        await manager._testRebuildActiveCapture(trigger: "stall")
        await manager._testRebuildActiveCapture(trigger: "stall")
        await manager._testRebuildActiveCapture(trigger: "stall")

        #expect(manager.state == .idle, "Exhausted dead-pipeline recovery must leave recording chrome")
        let message = try #require(manager.captureFailure?.message)
        #expect(!message.contains("Bluetooth"), "A stalled microphone is not a lost headset")
        #expect(session.rebuildAudioCaptureCallCount == 2)
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(!manager.ownsCaptureAudioSession)
    }

    @Test func bluetoothRouteLossSurfacesFailureAndAllowsExplicitRetry() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let playback = MockVoicePlaybackInterrupter()
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        manager.setPlaybackInterrupter(playback)
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        // The take ends as Stop would; the notice says the headset went and how to retry.
        #expect(manager.state == .idle)
        let message = try #require(manager.captureFailure?.message)
        #expect(message.contains("Bluetooth"))
        #expect(message.contains("try"))
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(playback.endCaptureInterruptionCallCount == 1)
        #expect(manager.activeRecordingSource == nil)
        #expect(!manager._testOperationInFlight)
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "retry")
        #expect(manager.state == .recording)
        await manager.cancelRecording()
    }

    @Test func routeLossNoticeBelongsToItsComposerGeneration() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "inline_mic_tap")
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        for owner: ComposerShared.VoiceInputOwner in [.inlineComposer, .expandedComposer] {
            #expect(ComposerShared.captureFailure(manager, owner: owner) != nil,
                    "Both presentations of the message composer show the take's notice")
        }
        _ = manager.beginStandaloneComposer(serverId: "different-composer", credentials: nil, connection: nil)
        #expect(ComposerShared.captureFailure(manager, owner: .inlineComposer) == nil,
                "A failed take must not surface in a later composer's generation")
    }

    @Test(arguments: [false, true])
    func sendDuringRouteLossDrainSubmitsTheKeptTake(expanded: Bool) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let stopEntered = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await stopEntered.open()
            await finishStop.wait()
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var draft = "Keep original draft"
        var prefix: String?
        var suppressed = false
        var focus = 0
        let text = DraftValue(get: { draft }, set: { draft = $0 })
        let before = DraftValue(get: { prefix }, set: { prefix = $0 })
        let keyboard = DraftValue(get: { suppressed }, set: { suppressed = $0 })
        try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
            baseText: draft, setText: text.set,
            setTextBeforeRecording: before.set,
            setSuppressKeyboard: keyboard.set,
            getFocusRequestID: { focus }, setFocusRequestID: { focus = $0 },
            playActivationHaptic: {}
        )
        session.yieldEvent(.partialTranscript("preview words"))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "preview words" })
        // The editor has already committed a partial preview before route loss.
        draft = (prefix ?? "") + manager.currentTranscript
        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        // The route loss ends the take as Stop would: its final pass is running.
        await stopEntered.wait()
        #expect(manager.state == .processing)
        #expect(draft == "Keep original draft preview words",
                "The take's words reach the draft before its final pass suspends")
        #expect(prefix == nil)
        await #expect(throws: VoiceInputError.self) {
            try await ComposerShared.startVoiceInput(
                manager: manager, keyboardLanguage: "en-US", owner: .expandedComposer,
                baseText: draft, setText: text.set,
                setTextBeforeRecording: before.set,
                setSuppressKeyboard: keyboard.set,
                getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: {}
            )
        }
        #expect(prefix == nil, "A rejected retry must not change the shared draft bindings")
        let owner: ComposerShared.VoiceInputOwner = expanded ? .expandedComposer : .inlineComposer
        // Match both Send entry points: processing skips voice finalization
        // and submits the stored binding, not currentComposerText's projection.
        if ComposerShared.ownsVoiceInput(manager, owner: owner), manager.isRecording || manager.isPreparing {
            await ComposerShared.finishOwnedVoiceInputBeforeSubmit(
                manager: manager, owner: owner,
                setText: text.set,
                getTextBeforeRecording: before.get, setTextBeforeRecording: before.set,
                setSuppressKeyboard: keyboard.set
            )
        }
        let submitted = draft
        #expect(submitted == "Keep original draft preview words")
        // Sending clears the editor. The end of the drain must not resurrect it.
        draft = ""
        await finishStop.open()
        await loss.value
        #expect(draft.isEmpty)
        #expect(manager.currentComposerCaptureFailure != nil)
    }

    /// A final pass still running after Stop says so at 5 s and again at 15 s, then reports
    /// how long the whole pass took once its text lands.
    @Test func slowFinalPassReportsItIsStillWaiting() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let clock = ManualNoticeClock()
        let session = MockVoiceSession()
        let release = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await release.wait()
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            finalPassWatchClock: clock.environment
        )
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            let stop = Task { await manager.stopRecording() }
            #expect(await waitForMainActorCondition { session.stopCallCount == 1 && clock.requested.contains(.seconds(5)) })
            clock.advance(by: .milliseconds(4_900))
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) {
                capture.events(named: AppDictationFinalPassWaiting.name).isEmpty
            })
            clock.advance(by: .milliseconds(100))
            #expect(await waitForMainActorCondition { capture.events(named: AppDictationFinalPassWaiting.name).count == 1 })
            clock.advance(by: .seconds(10))
            #expect(await waitForMainActorCondition { capture.events(named: AppDictationFinalPassWaiting.name).count == 2 })
            await release.open()
            _ = await stop.value
        }
        let waiting = capture.events(named: AppDictationFinalPassWaiting.name)
        #expect(waiting.map { $0.fields["waited_ms"] } == [5_000, 15_000])
        #expect(waiting.allSatisfy { $0.tags?["stop_path"] == "stop" && $0.tags?["voice_engine"] != nil })
        let pass = try #require(capture.events(named: AppDictationFinalPass.name).first)
        #expect(pass.tags?["result"] == "finished")
        #expect(pass.tags?["fallback"] == "none")
        #expect(pass.tags?["stop_path"] == "stop")
        #expect(pass.fields["duration_ms"] != nil)
    }

    /// A word typed while a lost take finishes is the person's: the take's final text does
    /// not overwrite it, and no final-pass diff shows over it.
    @Test func editDuringRouteLossDrainKeepsThePersonsText() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let stopEntered = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await stopEntered.open()
            await finishStop.wait()
            session?.yieldEvent(.replaceFinalTranscript(
                "check Tintoret then push", snap: true, committedText: "check Tintoret then push", activeText: ""
            ))
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            showsFinalPassChanges: { true }
        )
        var draft = "Note:"
        var prefix: String?
        let text = DraftValue(get: { draft }, set: { draft = $0 })
        try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
            baseText: draft, getText: text.get, setText: text.set,
            setTextBeforeRecording: { prefix = $0 }, setSuppressKeyboard: { _ in },
            getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: {}
        )
        session.yieldEvent(.replaceFinalTranscript(
            "check Tintarat then push", committedText: "check Tintarat then push", activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "check Tintarat then push" })
        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        await stopEntered.wait()
        #expect(draft == "Note: check Tintarat then push")
        #expect(prefix == nil)
        draft += " now"
        await finishStop.open()
        await loss.value

        #expect(draft == "Note: check Tintarat then push now", "The person's edit stays")
        #expect(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: draft) == nil)
        #expect(manager.currentComposerCaptureFailure != nil, "The notice still says the take stopped")
    }

    @Test(arguments: [false, true])
    func retiredComposerStartupCannotMutateCrossPresentationRetry(lateFailure: Bool) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let old = MockVoiceSession()
        let entered = AsyncGate()
        let resume = AsyncGate()
        old.startHandler = { await entered.open(); await resume.wait() }
        if lateFailure { old.startError = TestVoiceError("late startup failure") }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in old }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var draft = "Take A draft"
        var prefix: String?
        var inlineSuppressed = false
        var expandedSuppressed = false
        var haptics = 0
        let text = DraftValue(get: { draft }, set: { draft = $0 })
        let before = DraftValue(get: { prefix }, set: { prefix = $0 })
        let start = Task {
            try await ComposerShared.startVoiceInput(
                manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
                baseText: draft, setText: text.set,
                setTextBeforeRecording: before.set,
                setSuppressKeyboard: { inlineSuppressed = $0 },
                getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: { haptics += 1 }
            )
        }
        await entered.wait()
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        draft = "Take B edited draft"
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .expandedComposer,
            baseText: draft, setText: text.set,
            setTextBeforeRecording: before.set,
            setSuppressKeyboard: { expandedSuppressed = $0 },
            getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: { haptics += 1 }
        )
        let retryIdentity = manager.currentCaptureTakeIdentity()
        draft = "Take B edited draft new preview"
        // Remounted inline presentation has adopted B's keyboard suppression.
        inlineSuppressed = true
        await resume.open()
        await #expect(throws: CancellationError.self) { _ = try await start.value }
        #expect(prefix == "Take B edited draft ")
        #expect(draft == "Take B edited draft new preview")
        #expect(inlineSuppressed)
        #expect(expandedSuppressed)
        #expect(haptics == 1)
        #expect(manager.state == .recording)
        #expect(manager.currentCaptureTakeIdentity() == retryIdentity)
        #expect(retry.cancelCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func firstStreamFailureOwnsDrainDespiteRouteLossAndRetry() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let old = MockVoiceSession()
        let entered = AsyncGate()
        let resume = AsyncGate()
        // The failed take ends as Stop would; its stop is the hardware drain.
        old.stopHandler = { await entered.open(); await resume.wait() }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in old }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "old")
        old.finishEvents(throwing: TestVoiceError("late stream failure"))
        await entered.wait()
        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        // The first fatal event retires the take before its stop suspends.
        // A later route callback cannot take over that terminal outcome.
        let retired = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.currentCaptureTakeIdentity() == nil }
        }
        #expect(retired)
        #expect(manager.state == .processing, "Retry must wait for the first hardware drain to finish")
        #expect(access.deactivateAudioSessionCallCount == 0)
        await resume.open()
        await loss.value
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        if case .error(let message) = manager.state {
            #expect(message.contains("Dictation couldn’t continue"))
            #expect(!message.contains("late stream failure"))
        } else {
            Issue.record("The first terminal failure must survive competing route cleanup")
        }
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "retry")
        #expect(manager.state == .recording)
        #expect(manager.activeRecordingSource == "retry")
        #expect(retry.cancelCallCount == 0)
        #expect(access.deactivateAudioSessionCallCount == 1)
        await manager.cancelRecording()
    }

    @Test(arguments: [TestCaptureFailureKind.overflow, .analyzer, .transport])
    func captureFailureKeepsTheTakeWhileItsStopFinishes(failureKind: TestCaptureFailureKind) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let stopEntered = AsyncGate()
        let releaseStop = AsyncGate()
        // A failed take ends as Stop would: its stop is the hardware drain.
        session.stopHandler = { await stopEntered.open(); await releaseStop.wait() }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let access = MockVoiceInputSystemAccess()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        var draft = "Keep exact draft"
        var prefix: String?
        var focusID = 0
        var commits = 0
        let text = DraftValue(get: { draft }, set: {
            draft = $0
            commits += 1
        })
        _ = try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
            baseText: draft, setText: text.set,
            setTextBeforeRecording: { prefix = $0 },
            setSuppressKeyboard: { _ in },
            getFocusRequestID: { focusID }, setFocusRequestID: { focusID = $0 },
            playActivationHaptic: {}
        )
        let take = manager.currentCaptureTakeIdentity()
        session.yieldEvent(.partialTranscript("incomplete words"))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "incomplete words" })
        draft = (prefix ?? "") + manager.currentTranscript
        try await failureKind.finish(session)
        await stopEntered.wait()

        #expect(manager.captureFailure?.take == take)
        #expect(ComposerShared.captureFailure(manager, owner: .expandedComposer) != nil)
        #expect(draft == "Keep exact draft incomplete words")
        #expect(prefix == nil)
        #expect(commits == 1)
        #expect(manager.state == .processing)
        #expect(await manager.stopRecording().isEmpty)
        await manager.cancelRecording()
        #expect(manager.state == .processing, "Stop and Cancel cannot release a failed take's drain")
        #expect(session.stopCallCount == 1)
        #expect(access.deactivateAudioSessionCallCount == 0)
        await releaseStop.open()
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        #expect(session.cancelCallCount == 0)
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(commits == 1, "The drain's end must not write the draft again over later edits")
        if case .error(let message) = manager.state {
            #expect(message.contains(failureKind.messageFragment))
        } else {
            Issue.record("Fatal capture errors must remain a failed take, not idle")
        }
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "inline_mic_tap")
        #expect(manager.captureFailure == nil)
        await manager.cancelRecording()
    }

    @Test(arguments: TestCaptureFailureKind.allCases, [(false, false), (false, true), (true, false), (true, true)])
    func failureDuringStopKeepsTheTextSoFar(
        failureKind: TestCaptureFailureKind, finalization: (Bool, Bool)
    ) async throws {
        let (composerStop, suspendFlush) = finalization
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let flushFailed = AsyncGate()
        let releaseFlush = AsyncGate()
        session.stopHandler = {
            session.yieldEvent(.replaceFinalTranscript("incomplete final", snap: true))
            do {
                try await failureKind.finish(session)
            } catch {
                Issue.record(error)
                session.finishEvents()
            }
            await flushFailed.open()
            if suspendFlush { await releaseFlush.wait() }
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let access = MockVoiceInputSystemAccess()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        var draft = "Keep exact draft"
        var prefix: String?
        let text = DraftValue(get: { draft }, set: { draft = $0 })
        let prefixBinding = DraftValue(get: { prefix }, set: { prefix = $0 })
        _ = try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
            baseText: draft, setText: text.set,
            setTextBeforeRecording: prefixBinding.set,
            setSuppressKeyboard: { _ in },
            getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: {}
        )
        session.yieldEvent(.partialTranscript("incomplete preview"))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "incomplete preview" })
        draft = (prefix ?? "") + manager.currentTranscript
        let stop = Task {
            if composerStop {
                await ComposerShared.stopVoiceInput(
                    manager: manager,
                    setText: text.set,
                    getTextBeforeRecording: prefixBinding.get, setTextBeforeRecording: prefixBinding.set
                )
                return draft
            }
            return await manager.stopRecording()
        }
        await flushFailed.wait()
        if suspendFlush {
            #expect(await waitForMainActorCondition { manager.captureFailure != nil })
            #expect(manager.state == .processing)
            await manager.cancelRecording()
            #expect(await manager.stopRecording().isEmpty)
            #expect(access.deactivateAudioSessionCallCount == 0)
            await releaseFlush.open()
        }
        // A take that fails while finishing keeps what it heard, the final
        // segment that arrived before the failure included.
        #expect(await stop.value == (composerStop ? "Keep exact draft incomplete final" : "incomplete final"))
        if composerStop { #expect(prefix == nil) }
        #expect(manager.currentTranscript.isEmpty)
        #expect(manager.captureFailure != nil)
        #expect(ComposerShared.captureFailure(manager, owner: .inlineComposer) != nil)
        if case .error(let message) = manager.state {
            #expect(message.contains(failureKind.messageFragment))
        } else {
            Issue.record("Stop must preserve the terminal session error")
        }
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0, "Stop owns the flush; error publication must not start a competing cancel")
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(!manager.ownsCaptureAudioSession)
    }

    @Test(arguments: [false, true])
    func realTransportFailureDuringStopReturnsWithoutIncomingFinalAndAllowsRetry(failPCM: Bool) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let transport = TestDictationTransport()
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: incoming.stream
        )
        let sendEntered = AsyncGate()
        let failSend = AsyncGate()
        transport.onSendAudio = { _ in
            await sendEntered.open()
            if failPCM {
                await failSend.wait()
                throw WebSocketError.notConnected
            }
        }
        transport.onSendDictation = { message in
            if case .dictationStop = message { throw WebSocketError.notConnected }
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in TestPCMDictationSession(session) }
        let access = MockVoiceInputSystemAccess()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        var draft = "Keep exact draft"
        var prefix: String?
        let text = DraftValue(get: { draft }, set: { draft = $0 })
        let prefixBinding = DraftValue(get: { prefix }, set: { prefix = $0 })
        _ = try await ComposerShared.startVoiceInput(
            manager: manager, keyboardLanguage: "en-US", owner: .inlineComposer,
            baseText: draft, setText: text.set,
            setTextBeforeRecording: prefixBinding.set,
            setSuppressKeyboard: { _ in },
            getFocusRequestID: { 0 }, setFocusRequestID: { _ in }, playActivationHaptic: {}
        )
        incoming.continuation.yield(.dictationResult(text: "incomplete preview", snap: false))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "incomplete preview" })
        draft = (prefix ?? "") + manager.currentTranscript
        #expect(session._enqueuePCMForTesting(Data([1, 2])))
        await sendEntered.wait()
        var returned = false
        let stop = Task {
            let result = await manager.stopRecording()
            returned = true
            return result
        }
        if failPCM {
            #expect(await waitForMainActorCondition { manager.state == .processing })
        }
        await failSend.open() // Release a failed send, never a finalization gate.
        let didReturn = await waitForMainActorCondition { returned }
        #expect(didReturn, "Stop must return while incoming messages remain open forever")
        guard didReturn else { stop.cancel(); return }
        #expect(await stop.value == "incomplete preview", "A failed finish keeps the text the take had")
        #expect(draft == "Keep exact draft incomplete preview")
        #expect(manager.currentTranscript.isEmpty)
        #expect(manager.captureFailure != nil)
        if case .error(let message) = manager.state {
            #expect(message.contains("Dictation couldn’t continue"))
            #expect(!message.contains("Dictation connection lost"))
        } else { Issue.record("Fatal Stop must leave a persistent error") }
        #expect(!manager.ownsCaptureAudioSession)
        #expect(!manager._testOperationInFlight)
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(transport.closeCount == 1)
        #expect(!session._enqueuePCMForTesting(Data([3])))
        await session.cancel()
        await session.stop()
        #expect(transport.closeCount == 1, "Stop is the exactly-once cleanup owner")
        let retryTransport = TestDictationTransport()
        let retryIncoming = AsyncStream<ServerMessage>.makeStream()
        let retry = OppiDictationSession(
            transport: retryTransport, readinessTask: Task { nil }, messages: retryIncoming.stream
        )
        provider.makeSessionHandler = { _, _ in TestPCMDictationSession(retry) }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "inline_mic_tap")
        #expect(manager.state == .recording)
        #expect(manager.captureFailure == nil)
        #expect(manager.ownsCaptureAudioSession)
        #expect(retry._enqueuePCMForTesting(Data([4])))
        #expect(await waitForMainActorCondition { retryTransport.sentAudio == [Data([4])] })
        await manager.cancelRecording()
        #expect(retryTransport.closeCount == 1)
        withExtendedLifetime((incoming.continuation, retryIncoming.continuation)) {}
    }

    /// The owner's bug: a phone call mid-dictation cleared every dictated word. Whatever
    /// ends the take (a call, the connection dropping), the composer keeps the words the
    /// person saw, those still settling included. The end of the interruption starts
    /// nothing, and the next take appends to the kept words. Leaving the app ends nothing.
    @Test(arguments: TestDictationInterruption.allCases)
    func interruptedTakeStaysInTheComposerAndTheNextTakeAppends(_ interruption: TestDictationInterruption) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let systemEvents = NotificationCenter()
        var takes: [MockVoiceSession] = []
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in
            let take = MockVoiceSession()
            // A starved run can reach the stall watch; its rebuild keeps the take going.
            take.rebuildAudioCaptureError = nil
            takes.append(take)
            return take
        }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            systemEvents: systemEvents
        )
        // The chat's composer owner, fed its draft the way the chat feeds it.
        var content = ComposerBarContent.testDefault()
        content.text = "Typed first"
        content.voiceInputManager = manager
        let screen = ComposerOwnerTestScreen(content: content)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }
        screen.view.layoutIfNeeded()
        screen.composer.updatePropertiesIfNeeded()
        let views = captureFailureSubviews(screen.view)
        let mic = try #require(views.first { $0.accessibilityIdentifier == "chat.voiceInput" } as? UIControl)
        let editor = try #require(views.first { $0.accessibilityIdentifier == "chat.input" } as? UITextView)

        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        let first = try #require(takes.first)
        first.yieldEvent(.appendFinalTranscript("hello there"))
        // Still settling, but already on screen.
        first.yieldEvent(.partialTranscript(" general"))
        #expect(await waitForMainActorCondition { editor.text == "Typed first hello there general" })
        // Background audio keeps a take recording with the phone locked or another
        // app in front: he dictates while driving.
        systemEvents.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { manager.isRecording })

        switch interruption {
        case .audioSession:
            systemEvents.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        case .backendDrop:
            first.finishEvents(throwing: VoiceInputError.internalError("Dictation connection lost"))
        }
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession }, "The take must stop")
        #expect(screen.content.text == "Typed first hello there general")
        #expect(screen.content.textBeforeRecording == nil)
        #expect(await waitForMainActorCondition { editor.text == "Typed first hello there general" })
        // The composer says the take stopped and why.
        let expectedNotice = switch interruption {
        case .audioSession: "The headset or another app took the microphone. What you said so far was kept."
        case .backendDrop: "Dictation couldn’t continue. What you said so far was kept."
        }
        #expect(await waitForMainActorCondition {
            screen.composer.updatePropertiesIfNeeded()
            let views = captureFailureSubviews(screen.view)
            let shown = views.contains { $0.accessibilityIdentifier == "composer.dictationFailure" && !$0.isHidden }
            let message = views.first { $0.accessibilityIdentifier == "composer.dictationFailure.message" } as? UILabel
            return shown && message?.text == expectedNotice
        })

        // The interruption's end, even one that allows resuming, starts nothing.
        systemEvents.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { !manager.ownsCaptureAudioSession })
        #expect(takes.count == 1)

        // The mic dictates on after the kept words.
        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        #expect(takes.count == 2)
        let second = try #require(takes.last)
        second.yieldEvent(.appendFinalTranscript("and more"))
        #expect(await waitForMainActorCondition { editor.text == "Typed first hello there general and more" })
        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        #expect(screen.content.text == "Typed first hello there general and more")
    }

    /// Each way a take ends without Stop or Cancel is one interruption event that names it
    /// and says the words went back to the composer.
    @Test(arguments: [TelemetryTag.Interruption.audioSession, .routeLost, .backendDrop])
    func aTakeEndedWithoutStopRecordsItsInterruption(_ interruption: TelemetryTag.Interruption) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let systemEvents = NotificationCenter()
        // Its capture cannot be rebuilt, so a lost route ends the take.
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            systemEvents: systemEvents
        )
        var kept: String?
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test", onInterrupted: { kept = $0 })
            session.yieldEvent(.appendFinalTranscript("hello there"))
            #expect(await waitForMainActorCondition { manager.currentTranscript.contains("hello there") })
            switch interruption {
            case .audioSession:
                systemEvents.post(
                    name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
                )
            case .routeLost:
                await manager.handleLostBluetoothRoute(
                    rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                    previousHadBluetooth: true
                )
            case .backendDrop:
                session.finishEvents(throwing: VoiceInputError.internalError("Dictation connection lost"))
            }
            #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        }

        #expect(kept?.contains("hello there") == true)
        let events = capture.events(named: AppDictationInterrupted.name)
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event.tags?["interruption"] == interruption.rawValue)
        #expect(event.fields["kept_text"] == 1)
        #expect(event.fields["session_ms"] != nil)
    }

    /// iOS ending a take by interrupting the audio session shows the notice for every engine,
    /// keeps the words heard, and tags the reason iOS gave.
    @Test(arguments: [
        (UInt?.none, String?.none, "The headset or another app took the microphone. What you said so far was kept."),
        (AVAudioSession.InterruptionReason.default.rawValue, "other_session", "The headset or another app took the microphone. What you said so far was kept."),
        (AVAudioSession.InterruptionReason.builtInMicMuted.rawValue, "built_in_mic_muted", "The microphone was muted. What you said so far was kept."),
        (AVAudioSession.InterruptionReason.routeDisconnected.rawValue, "route_disconnected", "The headset or another app took the microphone. What you said so far was kept."),
        (UInt(99), "unknown", "The headset or another app took the microphone. What you said so far was kept."),
    ])
    func audioSessionInterruptionShowsNoticeAndTagsReason(
        rawReason: UInt?, expectedTag: String?, expectedMessage: String
    ) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let systemEvents = NotificationCenter()
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            systemEvents: systemEvents,
            noticeEnvironment: .neverExpiring
        )
        let owner = ComposerShared.VoiceInputOwner.inlineComposer
        var kept: String?
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(
                keyboardLanguage: "en-US", source: owner.rawValue, onInterrupted: { kept = $0 }
            )
            session.yieldEvent(.appendFinalTranscript("hello there"))
            #expect(await waitForMainActorCondition { manager.currentTranscript.contains("hello there") })
            var userInfo: [AnyHashable: Any] = [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            ]
            if let rawReason { userInfo[AVAudioSessionInterruptionReasonKey] = rawReason }
            systemEvents.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: userInfo)
            #expect(await waitForMainActorCondition { kept != nil })
        }

        #expect(kept == "hello there")
        #expect(manager.state == .idle)
        let notice = try #require(ComposerShared.captureFailure(manager, owner: owner))
        #expect(notice.message == expectedMessage)
        let event = try #require(capture.events(named: AppDictationInterrupted.name).first)
        #expect(event.tags?["interruption"] == "audio_session")
        #expect(event.tags?["audio_interruption_reason"] == expectedTag)
    }

    @Test(arguments: [
        ("disconnect", "not_connected"),
        ("server_error", "remote_error"),
        ("converter", "converter_failed"),
        ("invalid_format", "invalid_format"),
        ("engine_stopped", "engine_stopped"),
        ("overflow", "capture_buffer_overflow"),
        ("avfoundation", "avfoundation"),
        ("osstatus", "avfoundation"),
        ("non_bluetooth_route_lost", "route_lost"),
        ("bluetooth_route_lost", "bluetooth_route_lost"),
    ])
    func dictationCaptureErrorClassifiesRealFailureCauses(cause: String, expectedKind: String) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            switch cause {
            case "disconnect":
                session.finishEvents(throwing: VoiceInputError.dictationConnectionLost)
            case "server_error":
                session.finishEvents(throwing: VoiceInputError.remoteServerError("Server error: boom"))
            case "converter":
                session.finishEvents(throwing: VoiceInputError.audioConverterFailed("flush failed"))
            case "invalid_format":
                session.finishEvents(throwing: VoiceInputError.invalidAudioFormat("0 Hz"))
            case "engine_stopped":
                session.finishEvents(throwing: VoiceInputError.audioCaptureUnavailable)
            case "overflow":
                session.finishEvents(throwing: VoiceInputError.captureBufferOverflow)
            case "avfoundation":
                session.finishEvents(throwing: NSError(domain: "com.apple.coreaudio.avfaudio", code: 1936094051))
            case "osstatus":
                session.finishEvents(throwing: NSError(domain: NSOSStatusErrorDomain, code: -50))
            case "non_bluetooth_route_lost":
                await manager.handleAudioRouteChange(
                    rawReason: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
                    previousHadBluetooth: false
                )
            case "bluetooth_route_lost":
                await manager.handleLostBluetoothRoute(
                    rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                    previousHadBluetooth: true
                )
            default:
                Issue.record("Unknown cause \(cause)")
            }
            #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        }

        let events = capture.events(named: AppDictationCaptureError.name)
        #expect(events.count == 1)
        #expect(events.first?.tags?["error_kind"] == expectedKind)
    }

    /// A failed take reaches a mounted composer one of two ways. The manager ends it (`route`, a
    /// lost Bluetooth mic): the words come back through the take's interruption callbacks, as they
    /// do for an engine, analyzer or overflow error mid-take. Or the person's own Stop from the
    /// composer's mic fails (`transport_stop`): the composer's stop writes the words. Every error
    /// kind is covered without the composer by `captureFailureKeepsTheTakeWhileItsStopFinishes`
    /// and `failureDuringStopKeepsTheTextSoFar`.
    @Test(arguments: [false, true], ["route", "transport_stop"])
    func mountedComposerKeepsTheFailedTakeAndShowsItsNotice(expanded: Bool, failureKind: String) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let draft = CaptureFailureTestDraft()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hostView: UIView
        if expanded {
            let controller = ExpandedComposerViewController(
                configuration: ExpandedComposerConfiguration(
                    voiceInputManager: manager,
                    onSend: {},
                    onTextChange: { draft.text = $0 },
                    onTextBeforeRecordingChange: { draft.prefix = $0 }
                ),
                live: ExpandedComposerLiveState(
                    text: draft.text,
                    textBeforeRecording: draft.prefix,
                    busyStreamingBehavior: .steer,
                    thinkingLevel: .off,
                    colors: .placeholder,
                    thinkingTint: .systemBlue
                )
            )
            window.rootViewController = controller
            hostView = controller.view
        } else {
            // The chat's composer owner, fed the draft the way the chat feeds it.
            var content = ComposerBarContent.testDefault()
            content.text = draft.text
            content.textBeforeRecording = draft.prefix
            content.voiceInputManager = manager
            content.appliesOuterPadding = true
            let screen = ComposerOwnerTestScreen(content: content)
            screen.onEdit = { edited in
                draft.text = edited.text
                draft.prefix = edited.textBeforeRecording
            }
            // The failure notice must stay legible at a large text size.
            screen.traitOverrides.preferredContentSizeCategory = .accessibilityMedium
            window.rootViewController = screen
            hostView = screen.view
        }
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }
        hostView.layoutIfNeeded()
        // The composer's own mic, so the take and its end belong to the composer.
        let mic = try #require(captureFailureSubviews(hostView).first {
            $0.accessibilityIdentifier == (expanded ? "expanded.voiceInput" : "chat.voiceInput")
        } as? UIControl)
        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        session.yieldEvent(.partialTranscript("keep these words"))
        let previewed = await waitForTestCondition(timeoutMs: 1000) {
            await MainActor.run { draft.text.contains("keep these words") }
        }
        #expect(previewed)
        switch failureKind {
        case "transport_stop":
            session.stopHandler = { session.finishEvents(throwing: URLError(.networkConnectionLost)) }
            mic.sendActions(for: .touchUpInside)
        default:
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        let kept = await waitForTestCondition(timeoutMs: 1000) {
            await MainActor.run { draft.text == "Keep draft keep these words" && draft.prefix == nil }
        }
        #expect(kept, "The mounted composer keeps the failed take's words: \(draft.text)")
        hostView.layoutIfNeeded()
        let editors = captureFailureSubviews(hostView).compactMap { $0 as? UITextView }
        #expect(editors.contains { $0.text == "Keep draft keep these words" }, "Visible UIKit editor must match the kept draft")
        let owner: ComposerShared.VoiceInputOwner = expanded ? .expandedComposer : .inlineComposer
        let failure = try #require(ComposerShared.captureFailure(manager, owner: owner))
        // Both kinds end in this composer's captureFailure, so the view tree proves each one
        // shows the notice. Pixels (OCR) are checked once per presentation: that the notice
        // really paints, and stays legible at a large text size, does not depend on the kind.
        func visibleNotice() -> ComposerDictationFailureView? {
            hostView.layoutIfNeeded()
            return captureFailureSubviews(hostView).compactMap { $0 as? ComposerDictationFailureView }.first { view in
                var ancestor: UIView? = view
                while let current = ancestor {
                    if current.isHidden || current.alpha == 0 { return false }
                    ancestor = current.superview
                }
                return view.window != nil && view.bounds.height > 0
            }
        }
        #expect(await waitForMainActorCondition { visibleNotice() != nil })
        let notice = try #require(visibleNotice(), "The failure notice must be mounted and visible")
        let noticeViews = captureFailureSubviews(notice)
        let noticeLabels = noticeViews.compactMap { ($0 as? UILabel)?.text }
        #expect(noticeLabels.contains("Dictation stopped"))
        #expect(noticeLabels.contains(failure.message), "Visible failure must say why and what happened to the words")
        let retryButton = try #require(noticeViews.compactMap { $0 as? UIButton }.first {
            $0.accessibilityLabel == "Retry dictation"
        }, "Recovery action must be present")
        if failureKind == "route" {
            let screenshot = UIGraphicsImageRenderer(bounds: hostView.bounds).image { _ in
                hostView.drawHierarchy(in: hostView.bounds, afterScreenUpdates: true)
            }
            try screenshot.pngData()?.write(
                to: testArtifactURL("p1-\(failureKind)-failure-\(expanded ? "expanded" : "inline").png", in: "capture-failure")
            )
            let image = try #require(screenshot.cgImage)
            let recognize = VNRecognizeTextRequest()
            recognize.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: image).perform([recognize])
            let visibleText = (recognize.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            #expect(visibleText.contains("Dictation stopped"), "Failure title must actually render: \(visibleText)")
            #expect(visibleText.contains("was kept"), "Visible failure must say the words were kept")
            #expect(visibleText.contains("Retry dictation"), "Recovery action must actually render")
        }
        #expect(ComposerShared.captureFailure(manager, owner: .askCard) == nil)
        // Keeping the words is synchronous; capture cancellation is not. OCR/layout can
        // keep MainActor busy, so wait for the drain rather than retrying merely
        // because the kept draft and error notice have already rendered.
        #expect(await waitForMainActorCondition { !manager.ownsCaptureAudioSession })
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        retryButton.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        #expect(manager.captureFailure == nil)
        retry.yieldEvent(.partialTranscript("and more"))
        let appended = await waitForTestCondition(timeoutMs: 1000) {
            await MainActor.run { draft.text == "Keep draft keep these words and more" }
        }
        #expect(appended, "Retry dictates after the kept words: \(draft.text)")
        await manager.cancelRecording()
    }

    @Test func expectedRouteConfigurationDuringStartupDoesNotCancelCapture() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let entered = AsyncGate()
        let resume = AsyncGate()
        session.startHandler = { await entered.open(); await resume.wait() }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let start = Task { try await manager.startRecording(keyboardLanguage: "en-US", source: "test") }
        await entered.wait()

        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            previousHadBluetooth: false
        )
        // Replacing an idle A2DP output with HFP is self-inflicted setup, not a
        // lost Bluetooth microphone.
        await manager.handleAudioRouteChange(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: false
        )
        await resume.open()
        try await start.value

        #expect(manager.state == .recording)
        #expect(session.cancelCallCount == 0)
        #expect(session.rebuildAudioCaptureCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func routeLossDuringStartupCannotBecomeRecordingOrFallback() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let entered = AsyncGate()
        let resume = AsyncGate()
        session.startHandler = { await entered.open(); await resume.wait() }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        let start = Task { try await manager.startRecording(keyboardLanguage: "en-US", source: "test") }
        await entered.wait()
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        await resume.open()
        _ = try? await start.value
        if case .error = manager.state {} else { Issue.record("Route loss was hidden: \(manager.state)") }
        #expect(session.cancelCallCount == 1)
        #expect(access.activateBuiltInAudioSessionCallCount == 0)
        #expect(!manager._testOperationInFlight)
    }

    @Test func routeLossOwnsCleanupUntilStoppedAndIgnoresDuplicateNotification() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let stopEntered = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await stopEntered.open()
            await finishStop.wait()
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        await stopEntered.wait()
        #expect(manager.ownsCaptureAudioSession)
        #expect(access.deactivateAudioSessionCallCount == 0)
        await #expect(throws: VoiceInputError.self) {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "too-early")
        }
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        await finishStop.open()
        await loss.value
        #expect(!manager.ownsCaptureAudioSession)
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(manager.captureFailure != nil, "The lost route stays explicit in the notice")
    }

    @Test func retiredStartupCannotOverwriteRetryAfterRouteLoss() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let access = MockVoiceInputSystemAccess()
        let old = MockVoiceSession()
        let entered = AsyncGate()
        let resume = AsyncGate()
        old.startHandler = { await entered.open(); await resume.wait() }
        old.startError = TestVoiceError("late old capture failure")
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in old }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        let start = Task { try await manager.startRecording(keyboardLanguage: "en-US", source: "old") }
        await entered.wait()
        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )
        let retry = MockVoiceSession()
        provider.makeSessionHandler = { _, _ in retry }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "retry")
        await resume.open()
        _ = try? await start.value
        #expect(manager.state == .recording)
        #expect(manager.activeRecordingSource == "retry")
        #expect(retry.cancelCallCount == 0)
        #expect(access.activateBuiltInAudioSessionCallCount == 0)
        #expect(access.deactivateAudioSessionCallCount == 1)
        await manager.cancelRecording()
    }

    @Test func startRecordingKeepsActivePlaybackWhileActivatingMixedCapture() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        var events: [String] = []
        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.onActivateAudioSession = { events.append("activate") }

        let playback = MockVoicePlaybackInterrupter()
        playback.hasActivePlayback = true
        playback.isPlaybackActiveForCapture = true
        playback.onStop = { events.append("stopPlayback") }

        let session = MockVoiceSession()
        session.startHandler = { events.append("startCapture") }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setPlaybackInterrupter(playback)

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(manager.state == .recording)
        #expect(playback.stopCallCount == 0)
        #expect(playback.hasActivePlayback)
        #expect(systemAccess.lastInAppPlaybackActive)
        #expect(events == ["activate", "startCapture"])
        await manager.cancelRecording()
    }

    @Test func startRecordingDoesNotStopIdlePlaybackInterrupter() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let playback = MockVoicePlaybackInterrupter()
        playback.hasActivePlayback = false

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setPlaybackInterrupter(playback)

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(manager.state == .recording)
        #expect(playback.stopCallCount == 0)
        #expect(!systemAccess.lastInAppPlaybackActive)
        #expect(systemAccess.activateAudioSessionCallCount == 1)
        #expect(session.startCallCount == 1)
    }

    @Test func pausedPlaybackItemDoesNotForcePhoneMicRouting() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let playback = MockVoicePlaybackInterrupter()
        playback.hasActivePlayback = true
        playback.isPlaybackActiveForCapture = false
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        manager.setPlaybackInterrupter(playback)

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(!systemAccess.lastInAppPlaybackActive)
        await manager.cancelRecording()
        #expect(systemAccess.deactivateAudioSessionCallCount == 1)
    }

    @Test func standaloneAuthenticatedPlaybackContributesToCaptureRouting() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        let observer = manager.observeCaptureRelease(
            isPlaybackActive: { true },
            restorePlaybackSession: { true }
        )
        defer { manager.removeCaptureReleaseObserver(observer) }

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(systemAccess.lastInAppPlaybackActive)
        #expect(systemAccess.prefersNoSystemAlertInterruptions)
        await manager.cancelRecording()
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
        // Playback keeps the session, but a banner call must ring for it again.
        #expect(!systemAccess.prefersNoSystemAlertInterruptions)
    }

    @Test func activeRecordingSourceTracksCurrentOwner() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        #expect(manager.activeRecordingSource == nil)
        #expect(!manager.isActiveRecordingSource(ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue))

        try await manager.startRecording(
            keyboardLanguage: "en-US",
            source: ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue
        )

        #expect(manager.isActiveRecordingSource(ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue))
        #expect(!manager.isActiveRecordingSource(ComposerShared.VoiceInputOwner.inlineComposer.rawValue))

        _ = await manager.stopRecording()

        #expect(manager.activeRecordingSource == nil)
        #expect(!manager.isActiveRecordingSource(ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue))
    }

    @Test func micPresentationBlocksNonOwningInputs() {
        let manager = VoiceInputManager()
        manager._testState = .recording
        manager._testActiveRecordingSource = ComposerShared.VoiceInputOwner.reviewCommentInline.rawValue

        let ownerPresentation = ComposerShared.micButtonPresentation(for: manager, owner: .reviewCommentInline)
        let otherPresentation = ComposerShared.micButtonPresentation(for: manager, owner: .inlineComposer)

        #expect(ownerPresentation.isRecording)
        #expect(ownerPresentation.isEnabled)
        #expect(!otherPresentation.isRecording)
        #expect(!otherPresentation.isEnabled)
        #expect(otherPresentation.isBlockedByOtherOwner)
    }

    @Test func capturePlaybackSuppressionCoversRecordingAndStopsOnTeardown() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let playback = MockVoicePlaybackInterrupter()
        playback.hasActivePlayback = true
        playback.isPlaybackActiveForCapture = true
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setPlaybackInterrupter(playback)

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(manager.state == .recording)
        #expect(playback.beginCaptureInterruptionCallCount == 1)
        #expect(playback.endCaptureInterruptionCallCount == 0)

        _ = await manager.stopRecording()

        #expect(manager.state == .idle)
        #expect(playback.endCaptureInterruptionCallCount == 1)
        #expect(playback.hasActivePlayback)
        #expect(playback.stopCallCount == 0)
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
    }

    @Test func startRecordingProcessesSessionLifecycle() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(manager.state == .recording)
        #expect(manager.activeEngine == .classicDictation)
        #expect(manager.activeLanguageLabel == "EN")
        #expect(manager.routeIndicator == .onDevice)
        // The composer's mic button speaks the route, so VoiceOver says where dictation runs.
        let mic = ComposerShared.micButtonPresentation(for: manager, owner: .inlineComposer)
        #expect(mic.engineBadge == .onDevice)
        #expect(mic.accessibilityValue == "On-device")
        #expect(systemAccess.activateAudioSessionCallCount == 1)
        #expect(session.startCallCount == 1)

        let spectrum = VoiceSpectrumFrame(level: 0.6, bands: SIMD8(0.7, 0, 0.2, 0, 0.9, 0, 0, 0), flux: 12)
        session.yieldSpectrum(spectrum)
        session.yieldEvent(.partialTranscript("hel"))
        session.yieldEvent(.appendFinalTranscript("hello"))

        #expect(await waitForMainActorCondition { manager.voiceSpectrum == spectrum })
        #expect(ComposerShared.micButtonPresentation(for: manager, owner: .inlineComposer).voiceSpectrum == spectrum)
        #expect(await waitForMainActorCondition { manager.currentTranscript == "hello" })

        await manager.stopRecording()

        #expect(manager.state == .idle)
        #expect(manager.voiceSpectrum == .zero)
        #expect(manager.activeEngine == nil)
        #expect(manager.activeLanguageLabel == nil)
        #expect(systemAccess.deactivateAudioSessionCallCount == 1)
        #expect(session.stopCallCount == 1)
    }

    @Test func onDevicePartialStaysDraftUntilPauseThenSettles() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.onDevicePauseSettleDelay = .seconds(60)
        manager.setEngineSelection(.init(mode: .onDevice))

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        #expect(manager.state == .recording)
        session.yieldEvent(.partialTranscript("hello world"))
        #expect(await waitForMainActorCondition {
            manager.currentTranscript == "hello world"
                && manager.currentTranscriptVolatileSuffixLength == "hello world".count
        })

        manager.onDevicePauseSettleDelay = .milliseconds(20)
        session.yieldEvent(.partialTranscript("hello world"))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 })

        manager.onDevicePauseSettleDelay = .seconds(60)
        session.yieldEvent(.partialTranscript("hello world"))
        #expect(await waitForMainActorCondition {
            manager.currentTranscript == "hello world"
                && manager.currentTranscriptVolatileSuffixLength == 0
        })

        session.yieldEvent(.partialTranscript("hello world this"))
        #expect(await waitForMainActorCondition {
            manager.currentTranscriptVolatileSuffixLength == " this".count
        })

        await manager.cancelRecording()
    }

    @Test(arguments: [VoiceInputManager.TranscriptionEngine.classicDictation, .modernSpeech], [false, true])
    func onDeviceStopDropsDraftTintWhileProcessing(
        engine: VoiceInputManager.TranscriptionEngine, settled: Bool
    ) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        let enteredStop = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = {
            await enteredStop.open()
            await finishStop.wait()
            session.finishEvents()
        }
        let provider = MockVoiceProvider(
            id: engine == .modernSpeech ? .appleModernSpeech : .appleClassicDictation,
            engine: engine
        )
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        manager.onDevicePauseSettleDelay = settled ? .milliseconds(20) : .seconds(60)

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        session.yieldEvent(.partialTranscript("hello world"))
        #expect(await waitForMainActorCondition {
            manager.currentTranscript == "hello world"
                && manager.currentTranscriptVolatileSuffixLength == (settled ? 0 : "hello world".count)
        })
        if !settled {
            session.yieldEvent(.partialTranscript("hello world this"))
            #expect(await waitForMainActorCondition {
                manager.currentTranscript == "hello world this"
                    && manager.currentTranscriptVolatileSuffixLength == "hello world this".count
            })
        }

        let stop = Task { await manager.stopRecording() }
        await enteredStop.wait()
        #expect(manager.state == .processing)
        #expect(manager.currentTranscript == (settled ? "hello world" : "hello world this"))
        #expect(manager.currentTranscriptVolatileSuffixLength == 0)

        // A partial delivered during the stop drain must not restart draft tint; the
        // words on screen hold until the final text lands with its diff.
        session.yieldEvent(.partialTranscript("hello world this again"))
        #expect(await waitForMainActorCondition { manager.volatileTranscript == "hello world this again" })
        #expect(manager.currentTranscript == (settled ? "hello world" : "hello world this"))
        #expect(manager.currentTranscriptVolatileSuffixLength == 0)
        await finishStop.open()
        #expect(await stop.value == "hello world this again")
    }

    @Test func staleOnDevicePauseTimerMustNotSettleAfterANewerResult() {
        #expect(VoiceInputManager.shouldApplyOnDevicePauseSettle(
            cancelled: false, generation: 2, currentGeneration: 2, isRecording: true
        ))
        #expect(!VoiceInputManager.shouldApplyOnDevicePauseSettle(
            cancelled: true, generation: 2, currentGeneration: 2, isRecording: true
        ))
        #expect(!VoiceInputManager.shouldApplyOnDevicePauseSettle(
            cancelled: false, generation: 1, currentGeneration: 2, isRecording: true
        ))
        #expect(!VoiceInputManager.shouldApplyOnDevicePauseSettle(
            cancelled: false, generation: 2, currentGeneration: 2, isRecording: false
        ))
    }

    @Test func startRecordingWithOnDeviceOnlyRequestsMicPermission() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.hasMicPermission = true

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        try await manager.startRecording(source: "test")

        #expect(systemAccess.requestMicPermissionCallCount == 0)
        #expect(classicProvider.prepareSessionCallCount == 1)
        #expect(manager.state == .recording)
    }

    @Test func startRecordingWithOnDeviceHandlesMicDenial() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.hasMicPermission = false
        systemAccess.requestMicPermissionResult = false

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        try? await manager.startRecording(source: "test")

        #expect(systemAccess.requestMicPermissionCallCount == 1)
        #expect(manager.state == .error("Microphone permission denied"))
        #expect(classicProvider.prepareSessionCallCount == 0)
    }

    @Test func startRecordingWithServerDictationOnlyRequestsMicPermission() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.hasMicPermission = false
        systemAccess.requestMicPermissionResult = false

        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        let conn = ServerConnection()
        conn.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        manager.setServerConnection(conn)

        try? await manager.startRecording(source: "test")

        #expect(systemAccess.requestMicPermissionCallCount == 1)
        #expect(manager.state == .error("Microphone permission denied"))
        #expect(serverProvider.prepareSessionCallCount == 0)
    }

    @Test func cancelDuringPreparingCancelsProviderPreparationAndPreventsStaleRecording() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let session = MockVoiceSession()
        let gate = AsyncGate()

        classicProvider.prepareSessionHandler = { _ in
            await gate.wait()
            return VoiceProviderPreparation(audioFormat: nil, modelPath: .cold)
        }
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        let startTask = Task {
            try? await manager.startRecording(source: "test")
        }

        #expect(await waitForMainActorCondition { manager.state == .preparingModel })
        await manager.cancelRecording()
        await gate.open()
        await startTask.value

        #expect(manager.state == .idle)
        #expect(classicProvider.cancelPreparationCallCount == 1)
        #expect(session.startCallCount == 0)
        #expect(manager.activeEngine == nil)
    }

    @Test func resultsStreamFailureTransitionsToErrorAndCleansUpSession() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(source: "test")
        session.yieldEvent(.replaceFinalTranscript("hello"))
        session.finishEvents(throwing: TestVoiceError("stream blew up"))

        #expect(await waitForMainActorCondition {
            if case .error(let message) = manager.state {
                return message.contains("Dictation couldn’t continue")
            }
            return false
        })
        #expect(systemAccess.deactivateAudioSessionCallCount == 1)
        #expect(manager.currentTranscript.isEmpty)
        #expect(manager.activeEngine == nil)
        #expect(manager.captureFailure?.source == "test")
    }

    @Test func startRecordingFailureCleansUpAudioSessionAndRethrows() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        session.startError = TestVoiceError("start failed")

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        await #expect(throws: TestVoiceError.self) {
            try await manager.startRecording(source: "test")
        }

        #expect(systemAccess.activateAudioSessionCallCount == 2)
        #expect(systemAccess.deactivateAudioSessionCallCount == 1)
        #expect(manager.activeEngine == nil)
        #expect(manager.activeLanguageLabel == nil)
        #expect(manager.voiceSpectrum == .zero)
        #expect({
            if case .error("start failed") = manager.state {
                return true
            }
            return false
        }())
    }

    @Test(arguments: [true, false])
    func serverCaptureStartFailureRetriesWithFreshPreparation(engineThrew: Bool) async throws {
        let systemAccess = MockVoiceInputSystemAccess()
        let firstSession = MockVoiceSession()
        // Both a throwing engine and one that silently stops without PCM must
        // reach the built-in safety net after the same-route restart is exhausted.
        firstSession.startError = engineThrew
            ? NSError(domain: "com.apple.coreaudio.avfaudio", code: 1936094051)
            : VoiceInputError.audioCaptureUnavailable
        let secondSession = MockVoiceSession()
        var sessions = [firstSession, secondSession]
        let provider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        provider.makeSessionHandler = { _, _ in sessions.removeFirst() }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        manager.setServerCredentials(ServerCredentials(
            host: "localhost", port: 7749, token: "test-token", name: "test", scheme: .http
        ))
        manager.setServerConnection(serverDictationConnection())

        try await manager.startRecording(keyboardLanguage: "en-US", source: "inline_mic_tap")

        #expect(manager.state == .recording)
        #expect(manager.activeEngine == .serverDictation)
        #expect(systemAccess.activateBuiltInAudioSessionCallCount == 1)
        #expect(provider.prepareSessionCallCount == 2, "A cancelled remote take cannot reuse its readiness task or stream")
        #expect(provider.makeSessionCallCount == 2)
        #expect(firstSession.cancelCallCount == 1)
        #expect(secondSession.startCallCount == 1)
        #expect(systemAccess.activateAudioSessionCallCount == 2)
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
        await manager.cancelRecording()
    }

    @Test(arguments: [true, false])
    func remoteCaptureRetryIsBoundedAndDoesNotRetryNetworkErrors(isAudioError: Bool) async {
        let systemAccess = MockVoiceInputSystemAccess()
        let provider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        provider.makeSessionHandler = { _, _ in
            let session = MockVoiceSession()
            session.startError = isAudioError
                ? NSError(domain: "com.apple.coreaudio.avfaudio", code: 1936094051)
                : NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            return session
        }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        manager.setServerCredentials(ServerCredentials(
            host: "localhost", port: 7749, token: "test-token", name: "test", scheme: .http
        ))
        manager.setServerConnection(serverDictationConnection())
        await #expect(throws: NSError.self) { try await manager.startRecording(source: "test") }
        #expect(provider.prepareSessionCallCount == (isAudioError ? 2 : 1))
        #expect(provider.makeSessionCallCount == (isAudioError ? 2 : 1))
        #expect(systemAccess.activateBuiltInAudioSessionCallCount == (isAudioError ? 1 : 0))
        #expect(!manager.isRecording)
        #expect(!manager._testOperationInFlight)
        #expect(manager.activeRecordingSource == nil)
    }

    @Test func cancelledCaptureStartDoesNotRetry() async throws {
        let systemAccess = MockVoiceInputSystemAccess()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in
            let session = MockVoiceSession()
            session.startError = CancellationError()
            return session
        }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        try await manager.startRecording(source: "test")
        #expect(manager.state == .idle)
        #expect(provider.makeSessionCallCount == 1)
        #expect(systemAccess.activateBuiltInAudioSessionCallCount == 0)
        #expect(!manager._testOperationInFlight)
    }

    @Test func startRecordingRetriesOnDeviceSessionStartAfterAudioReset() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let firstSession = MockVoiceSession()
        firstSession.startError = TestVoiceError("first start failed")
        let secondSession = MockVoiceSession()
        var sessions = [firstSession, secondSession]

        let modernProvider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        modernProvider.makeSessionHandler = { _, _ in
            sessions.removeFirst()
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [modernProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        try await manager.startRecording(source: "test")

        #expect(manager.state == .recording)
        #expect(manager.activeEngine == .modernSpeech)
        #expect(modernProvider.makeSessionCallCount == 2)
        #expect(firstSession.startCallCount == 1)
        #expect(firstSession.cancelCallCount == 1)
        #expect(secondSession.startCallCount == 1)
        #expect(systemAccess.activateAudioSessionCallCount == 2)
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
    }

    /// Engine Server while the server's dictation backend is not ready (no connection, or no
    /// `capabilities.dictationStream`): the take uses on-device dictation instead of failing.
    @Test(arguments: [false, true])
    func remoteModeWithoutServerDictationFallsBackToOnDevice(connected: Bool) async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let onDeviceProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [onDeviceProvider, serverProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        if connected {
            let credentials = ServerCredentials(
                host: "localhost", port: 7749, token: "test-token", name: "test-server", scheme: .http
            )
            manager.setServerCredentials(credentials)
            let conn = ServerConnection()
            _ = await configureTestConnection(conn, credentials: credentials)
            // Connected, but the server reports its dictation backend down.
            conn.setSplitStreamCapabilitiesForTesting(dictationStream: false)
            manager.setServerConnection(conn)
        }

        try? await manager.startRecording(source: "test")

        #expect(serverProvider.prepareSessionCallCount == 0)
        #expect(onDeviceProvider.prepareSessionCallCount == 1)
        #expect(manager.activeEngine == .classicDictation)
        #expect(manager.state == .recording)
        await manager.cancelRecording()
    }

    /// A server that advertises dictation gets the take; errors come from its stream.
    @Test func remoteModeWithAdvertisedServerDictationUsesServerProvider() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let onDeviceProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [onDeviceProvider, serverProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        let credentials = ServerCredentials(
            host: "localhost", port: 7749,
            token: "test-token",
            name: "test-server",
            scheme: .http
        )
        manager.setServerCredentials(credentials)
        let conn = ServerConnection()
        _ = await configureTestConnection(conn, credentials: credentials)
        conn.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        manager.setServerConnection(conn)

        try await manager.startRecording(source: "test")

        #expect(serverProvider.prepareSessionCallCount == 1)
        #expect(onDeviceProvider.prepareSessionCallCount == 0)
        #expect(manager.state == .recording)
        // The composer's mic names the server route to VoiceOver.
        let mic = ComposerShared.micButtonPresentation(for: manager, owner: .inlineComposer)
        #expect(mic.engineBadge == .remote)
        #expect(mic.accessibilityValue == "Server")
    }

    /// A take reports how it captured the microphone, so the owner's A/B can tell a raw
    /// take from a voice-processed one in `app.dictation_end` without reading device logs.
    @Test func aTakeReportsItsDictationCaptureMode() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: AppPreferenceStore.DictationCapture.modeKey)
        defer { UserDefaults.standard.removeObject(forKey: AppPreferenceStore.DictationCapture.modeKey) }

        let systemAccess = MockVoiceInputSystemAccess()
        var session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )

        // Nothing stored: today's capture, named in the take's own event. The mode is read
        // once when the take starts; a change while it prepares or records is the next
        // take's business, so the session, microphone and end event keep this one.
        provider.prepareSessionHandler = { _ in
            UserDefaults.standard.set(
                AppPreferenceStore.DictationCapture.Mode.voiceProcessingIsolation.rawValue,
                forKey: AppPreferenceStore.DictationCapture.modeKey
            )
            return VoiceProviderPreparation(audioFormat: nil, modelPath: .cold)
        }
        let rawCapture = TelemetryCapture()
        try await rawCapture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
            session.yieldEvent(.partialTranscript("hello"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
                !manager.currentTranscript.isEmpty
            })
            _ = await manager.stopRecording()
        }
        #expect(systemAccess.lastCaptureMode == .raw)
        let rawEnd = try #require(rawCapture.events(named: "app.dictation_end").last)
        #expect(rawEnd.tags?["dictation_capture"] == "raw")
        #expect(rawEnd.tags?["microphone_mode"] != nil)

        UserDefaults.standard.set(
            AppPreferenceStore.DictationCapture.Mode.voiceProcessingIsolation.rawValue,
            forKey: AppPreferenceStore.DictationCapture.modeKey
        )
        // A finished session cannot take again: the next take gets its own.
        session = MockVoiceSession()
        let isolatedCapture = TelemetryCapture()
        try await isolatedCapture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
            session.yieldEvent(.partialTranscript("hello again"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
                !manager.currentTranscript.isEmpty
            })
            _ = await manager.stopRecording()
        }
        let isolatedEnd = try #require(isolatedCapture.events(named: "app.dictation_end").last)
        #expect(isolatedEnd.tags?["dictation_capture"] == "voice_processing_isolation")
    }

    /// The system lists microphone modes only while voice processing captures. A take offers
    /// the control once it records in the mode that offers it, not while it is still starting,
    /// and only the composer that owns the take shows it.
    @Test func aVoiceIsolationTakeOffersMicrophoneModesOnlyOnceItRecords() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        defer { UserDefaults.standard.removeObject(forKey: AppPreferenceStore.DictationCapture.modeKey) }

        let systemAccess = MockVoiceInputSystemAccess()
        var session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess
        )
        #expect(!manager.offersMicrophoneModes)

        for mode in AppPreferenceStore.DictationCapture.Mode.allCases {
            UserDefaults.standard.set(mode.rawValue, forKey: AppPreferenceStore.DictationCapture.modeKey)
            session = MockVoiceSession()
            var offeredWhileStarting = false
            systemAccess.onActivateAudioSession = { offeredWhileStarting = manager.offersMicrophoneModes }

            try await manager.startRecording(keyboardLanguage: "en-US", source: "inline_mic_tap")
            let offers = mode == .voiceProcessingIsolation
            #expect(!offeredWhileStarting, "\(mode): the take is still starting when its audio session activates")
            #expect(manager.offersMicrophoneModes == offers, "\(mode)")
            #expect(ComposerShared.offersMicrophoneModes(manager, owner: .inlineComposer) == offers, "\(mode)")
            #expect(!ComposerShared.offersMicrophoneModes(manager, owner: .askCard), "\(mode): not this surface's take")

            await manager.cancelRecording()
            #expect(!manager.offersMicrophoneModes, "\(mode): the take is over")
        }
    }

    /// Server dictation auto-detects the spoken language, so its telemetry `locale` tag reports
    /// `"auto"` regardless of keyboard; Apple on-device dictation follows the keyboard locale.
    @Test func serverTelemetryLocaleIsAutoWhileAppleTelemetryLocaleFollowsKeyboard() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let appleSession = MockVoiceSession()
        let appleProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        appleProvider.makeSessionHandler = { _, _ in appleSession }
        let serverSession = MockVoiceSession()
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        serverProvider.makeSessionHandler = { _, _ in serverSession }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [appleProvider, serverProvider]),
            routeResolver: VoiceInputRouteResolver(isAvailable: { _, _ in true }),
            systemAccess: systemAccess
        )
        let credentials = ServerCredentials(
            host: "localhost", port: 7749, token: "test-token", name: "test-server", scheme: .http
        )
        manager.setServerCredentials(credentials)
        let conn = ServerConnection()
        _ = await configureTestConnection(conn, credentials: credentials)
        conn.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        manager.setServerConnection(conn)

        // 1. Server take under a Chinese keyboard -> telemetry locale is "auto".
        let serverCapture = TelemetryCapture()
        try await serverCapture.run {
            manager.setEngineSelection(.init(mode: .remote))
            try await manager.startRecording(keyboardLanguage: "zh-Hans", source: "composer_mic")
            serverSession.yieldEvent(.partialTranscript("hello"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
                !manager.currentTranscript.isEmpty
            })
            _ = await manager.stopRecording()
        }
        let serverSetup = try #require(serverCapture.events(named: "app.dictation_setup").last)
        let serverFirst = try #require(serverCapture.events(named: "app.dictation_first_result").last)
        let serverEnd = try #require(serverCapture.events(named: "app.dictation_end").last)
        #expect(serverSetup.tags?["locale"] == "auto")
        #expect(serverFirst.tags?["locale"] == "auto")
        #expect(serverEnd.tags?["locale"] == "auto")
        #expect(serverProvider.lastContext?.locale.identifier(.bcp47) == "zh-Hans")

        // 2. Apple on-device take under a Japanese keyboard -> provider & telemetry keep keyboard locale.
        let appleCapture = TelemetryCapture()
        try await appleCapture.run {
            manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
            try await manager.startRecording(keyboardLanguage: "ja-JP", source: "composer_mic")
            appleSession.yieldEvent(.partialTranscript("こんにちは"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
                !manager.currentTranscript.isEmpty
            })
            _ = await manager.stopRecording()
        }
        let appleSetup = try #require(appleCapture.events(named: "app.dictation_setup").last)
        let appleFirst = try #require(appleCapture.events(named: "app.dictation_first_result").last)
        let appleEnd = try #require(appleCapture.events(named: "app.dictation_end").last)
        #expect(appleSetup.tags?["locale"] == "ja-JP")
        #expect(appleFirst.tags?["locale"] == "ja-JP")
        #expect(appleEnd.tags?["locale"] == "ja-JP")
        #expect(appleProvider.lastContext?.locale.identifier(.bcp47) == "ja-JP")
    }

    /// server dictation advertised but remote setup fails — remote mode should surface the
    /// server failure instead of silently retrying on-device.
    @Test func remoteModeWithAsrAvailableButServerSetupFailureFailsClearly() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let onDeviceProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        serverProvider.prepareSessionHandler = { _ in
            throw VoiceInputError.remoteRequestTimedOut
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [onDeviceProvider, serverProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .remote))
        manager.setServerCredentials(ServerCredentials(
            host: "localhost", port: 7749,
            token: "test-token",
            name: "test-server",
            scheme: .http
        ))

        let conn = ServerConnection()
        conn.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        manager.setServerConnection(conn)

        try? await manager.startRecording(source: "test")

        #expect(serverProvider.prepareSessionCallCount == 1)
        #expect(onDeviceProvider.prepareSessionCallCount == 0)
        #expect(manager.state == .error("Remote ASR request timed out. Check server load or network latency."))
        #expect(manager.activeEngine == nil)
    }

    // MARK: - Send-while-recording: stop awaits final transcript

    /// Verifies that stopRecording() waits for the final transcript event
    /// before returning. This is critical for send-while-recording: the caller
    /// must see the corrected transcript before sending the message.
    @Test func stopRecordingAwaitsServerFinalTranscript() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // Simulate streaming partial results (append doesn't trigger typewriter)
        session.yieldEvent(.appendFinalTranscript("hello world"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "hello world" })

        // Configure stop to simulate server delay: yield corrected final transcript,
        // then finish the event stream (mimics dictation_final arrival).
        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.yieldEvent(.replaceFinalTranscript("Hello, world!"))
            session.finishEvents()
        }

        // stopRecording returns the corrected transcript captured before teardown
        let finalTranscript = await manager.stopRecording()

        #expect(finalTranscript == "Hello, world!",
                "stopRecording must wait for final transcript before returning")
        // After teardown, transcript state is cleared to prevent stale observations
        #expect(manager.currentTranscript.isEmpty,
                "currentTranscript must be empty after stop to prevent onChange leaks")
        #expect(manager.state == .idle)
    }

    /// Verifies that the transcript seen after stopRecording() includes
    /// the replaceFinalTranscript event, not just the last partial.
    @Test func stopRecordingReplacesStreamingTextWithFinal() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // Streaming text preview (use append to avoid typewriter)
        session.yieldEvent(.appendFinalTranscript("switching back to and we'll see"))
        #expect(await waitForMainActorCondition {
            manager.finalizedTranscript == "switching back to and we'll see"
        })

        // Stop yields the final transcript (replace overwrites the append)
        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.yieldEvent(.replaceFinalTranscript(
                "switching back to English, and we'll see"
            ))
            session.finishEvents()
        }

        let finalTranscript = await manager.stopRecording()

        #expect(finalTranscript == "switching back to English, and we'll see",
                "Final transcript must replace streaming text")
        #expect(manager.currentTranscript.isEmpty,
                "currentTranscript must be empty after stop")
    }

    /// Verifies that typewriter animation is committed during stop so
    /// currentTranscript returns the full text, not a partial reveal.
    /// This ensures send-while-animating captures the complete transcript.
    @Test func stopRecordingCommitsAnimationBeforeFinalTranscript() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // Trigger typewriter animation via replaceFinalTranscript during recording
        session.yieldEvent(.replaceFinalTranscript("hello world this is a longer sentence"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript.contains("hello") })

        // Typewriter might still be animating — displayText could be partial
        let preStop = manager.typewriterAnimator.isAnimating

        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.yieldEvent(.replaceFinalTranscript("Hello world, this is a longer sentence."))
            session.finishEvents()
        }

        let finalTranscript = await manager.stopRecording()

        // After stop: no animation, return value has full corrected text
        #expect(!manager.typewriterAnimator.isAnimating,
                "Animation must be finished after stop")
        #expect(finalTranscript == "Hello world, this is a longer sentence.",
                "Final corrected text must be returned by stopRecording")
        #expect(manager.currentTranscript.isEmpty,
                "currentTranscript must be empty after stop")
    }

    /// Cohere's 160 ms live steps show at once; server dictation's bursts keep the typed reveal.
    @Test(arguments: [VoiceInputManager.TranscriptionEngine.cohere, .serverDictation])
    func liveReplacementRevealFollowsTheEngine(engine: VoiceInputManager.TranscriptionEngine) async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: engine == .cohere ? .cohere : .oppiServer, engine: engine)
        provider.makeSessionHandler = { _, _ in session }
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess()
        )
        if engine == .cohere {
            manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        } else {
            manager.setEngineSelection(.init(mode: .remote))
            manager.setServerCredentials(ServerCredentials(
                host: "localhost", port: 7749, token: "test-token", name: "test", scheme: .http
            ))
            manager.setServerConnection(serverDictationConnection())
        }
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        #expect(manager.activeEngine == engine)

        let text = "ship the build tonight once the checks pass"
        session.yieldEvent(.replaceFinalTranscript(
            text,
            committedText: "ship the build",
            activeText: "tonight once the checks pass"
        ))
        if engine == .cohere {
            #expect(await waitForMainActorCondition { manager.finalizedTranscript == text })
            #expect(manager.currentTranscript == text)
            #expect(!manager.typewriterAnimator.isAnimating)
        } else if !UIAccessibility.isReduceMotionEnabled {
            #expect(await waitForMainActorCondition {
                manager.finalizedTranscript == text && manager.typewriterAnimator.isAnimating
            }, "server dictation should still type out a burst")
        }

        await manager.cancelRecording()
    }

    // MARK: - Send-while-recording: transcript clearing prevents stale observation

    /// Regression test for the send-while-dictating bug.
    ///
    /// When the user taps send during voice recording, handleSend() sets
    /// textBeforeRecording = nil (disabling onChange sync), then awaits
    /// stopRecording(), then calls onSend() which asynchronously clears text.
    ///
    /// Without the fix, currentTranscript retained the final value after stop,
    /// and a late SwiftUI onChange could re-populate the text field after clearing.
    ///
    /// The fix: teardownSession() clears finalizedTranscript and volatileTranscript,
    /// so currentTranscript is empty after stop. No late observation can leak.
    @Test func sendWhileRecordingClearsTranscriptToPreventStaleObservation() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // Simulate streaming dictation updates
        session.yieldEvent(.replaceFinalTranscript("hello world"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript.contains("hello") })

        // Stop yields the final transcript (like dictation_final)
        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.yieldEvent(.replaceFinalTranscript("Hello, world!"))
            session.finishEvents()
        }

        // Simulate the handleSend() flow: stop then check state
        let finalTranscript = await manager.stopRecording()

        // The return value has the corrected transcript
        #expect(finalTranscript == "Hello, world!")

        // Critical assertion: currentTranscript must be empty after stop.
        // This prevents any late SwiftUI onChange(of: currentTranscript) from
        // re-populating a text field that was cleared by onSend().
        #expect(manager.currentTranscript.isEmpty,
                "currentTranscript must be empty after stop to prevent text field re-population")
        #expect(manager.finalizedTranscript.isEmpty,
                "finalizedTranscript must be cleared by teardown")
        #expect(manager.volatileTranscript.isEmpty,
                "volatileTranscript must be cleared by teardown")

        // Simulate what onSend does: clear a text binding
        var textBinding = "Hello, world!"
        textBinding = ""  // onSend clears

        // Wait to verify no late transcript update re-populates
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) {
            manager.currentTranscript.isEmpty
        }, "currentTranscript must stay empty after stop — no late updates")

        // The text binding stays cleared
        #expect(textBinding.isEmpty, "Text must stay cleared after send")
    }

    /// A take that reaches its length limit (Cohere keeps 30 minutes of audio) ends as
    /// Stop would: the final pass runs, the caller keeps the final text, the notice says why.
    @Test func takeAtItsLengthLimitEndsAsStopWould() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: ManualNoticeClock().environment,
            showsFinalPassChanges: { true }
        )
        var kept: String?
        try await manager.startRecording(
            keyboardLanguage: "en-US",
            source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            onInterrupted: { kept = $0 }
        )
        session.yieldEvent(.replaceFinalTranscript("check Tintarat", committedText: "check Tintarat", activeText: ""))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "check Tintarat" })
        session.stopHandler = { @MainActor [weak session] in
            session?.yieldEvent(.replaceFinalTranscript(
                "check Tintoret", snap: true, committedText: "check Tintoret", activeText: ""
            ))
            session?.finishEvents()
        }

        session.yieldEvent(.captureLimitReached)

        #expect(await waitForMainActorCondition { kept == "check Tintoret" })
        #expect(session.stopCallCount == 1)
        #expect(session.cancelCallCount == 0)
        #expect(manager.currentComposerFinalPass?.diff.finalText == "check Tintoret")
        #expect(manager.currentComposerCaptureFailure?.message == VoiceInputManager.captureLimitMessage)
    }

    /// A final the server marked incomplete keeps its text in the draft and
    /// shows the dictation notice.
    @Test func incompleteFinalKeepsTakeTextAndShowsNotice() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let owner = ComposerShared.VoiceInputOwner.inlineComposer

        try await manager.startRecording(keyboardLanguage: "en-US", source: owner.rawValue)
        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.yieldEvent(.replaceFinalTranscript("hello wor", snap: true))
            session.yieldEvent(.transcriptIncomplete)
            session.finishEvents()
        }

        var draft = "note: "
        await ComposerShared.stopVoiceInput(
            manager: manager,
            setText: { draft = $0 },
            getTextBeforeRecording: { "note: " },
            setTextBeforeRecording: { _ in }
        )

        #expect(draft == "note: hello wor")
        #expect(manager.state == .idle)
        let notice = try #require(ComposerShared.captureFailure(manager, owner: owner))
        #expect(notice.message == VoiceInputManager.incompleteTakeMessage)
        #expect(ComposerShared.currentComposerText(
            storedText: draft, textBeforeRecording: "note: ", manager: manager, owner: owner
        ) == "note: hello wor")
    }

    /// Verifies that stopRecording returns the correct transcript even when
    /// the typewriter animator was mid-animation at the time of stop.
    @Test func stopRecordingReturnValueIncludesAnimatedText() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // Trigger typewriter animation (replace during recording starts animation)
        session.yieldEvent(.replaceFinalTranscript("a]longer sentence that takes time to animate"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript.contains("longer") })

        // Stop without a corrective final — just finish the stream.
        // The committed animation text should be returned.
        session.stopHandler = { @MainActor [weak session] in
            guard let session else { return }
            session.finishEvents()
        }

        let result = await manager.stopRecording()

        #expect(result == "a]longer sentence that takes time to animate",
                "Return value must contain committed animation text")
        #expect(manager.currentTranscript.isEmpty)
    }

    /// When the server does NOT provide committedText/activeText, the manager
    /// must infer the split from the previous committedText state using the
    /// splitActiveText heuristic. This is the path non-Oppi providers use.
    @Test func replaceTranscriptInfersSplitFromPreviousStateWithoutExplicitFields() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        // First replace without explicit split — no prior committedText,
        // so the entire text becomes volatile (heuristic else branch).
        session.yieldEvent(.replaceFinalTranscript("Hello world."))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world." })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "Hello world.".count,
                "Before any snap, the full visible transcript should stay volatile")

        // Snap without explicit split — settles everything.
        session.yieldEvent(.replaceFinalTranscript("Hello world.", snap: true))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 },
                "A snap should settle the visible text immediately")

        // Second replace without explicit split — heuristic should detect that
        // "Hello world." is already committed and treat "testing now" as active.
        session.yieldEvent(.replaceFinalTranscript("Hello world. testing now"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world. testing now" })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "testing now".count,
                "Heuristic split should keep only the new tail volatile")

        await manager.cancelRecording()
    }

    @Test func replaceTranscriptUsesExplicitCommittedAndActiveSplitFromProxy() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        session.yieldEvent(.replaceFinalTranscript(
            "Hello world.",
            committedText: "",
            activeText: "Hello world."
        ))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world." })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "Hello world.".count,
                "Before the first segment commit, the full visible transcript should stay volatile")

        session.yieldEvent(.replaceFinalTranscript(
            "Hello world.",
            snap: true,
            committedText: "Hello world.",
            activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 },
                "A snap/segment commit should settle the visible text immediately")

        session.yieldEvent(.replaceFinalTranscript(
            "Hello world. testing now",
            committedText: "Hello world.",
            activeText: "testing now"
        ))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world. testing now" })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "testing now".count,
                "With an explicit proxy split, only the active tail should stay volatile")

        await manager.cancelRecording()
    }

    @Test func replaceTranscriptDoesNotBleedCommittedTextWhenHeuristicSplitFailsAfterChunkCommit() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        session.yieldEvent(.replaceFinalTranscript(
            "Hello wurld.",
            snap: true,
            committedText: "Hello wurld.",
            activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 })

        session.yieldEvent(.replaceFinalTranscript("Hello world. testing now"))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world. testing now" })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "testing now".count,
                "A corrected committed chunk must stay settled when the heuristic split fails")

        await manager.cancelRecording()
    }

    @Test func replaceTranscriptDoesNotBleedCommittedTextWhenExplicitSplitRetreats() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        session.yieldEvent(.replaceFinalTranscript(
            "Hello world.",
            snap: true,
            committedText: "Hello world.",
            activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 })

        session.yieldEvent(.replaceFinalTranscript(
            "Hello world. testing now",
            committedText: "Hello",
            activeText: "world. testing now"
        ))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == "Hello world. testing now" })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "testing now".count,
                "Once a chunk is committed, later proxy splits must not repaint it as volatile")

        await manager.cancelRecording()
    }

    @Test func replaceTranscriptDoesNotBleedCommittedTextWhenCorrectionChangesCommittedPrefixLength() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )

        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        session.yieldEvent(.replaceFinalTranscript(
            "screen recording stopped",
            snap: true,
            committedText: "screen recording stopped",
            activeText: ""
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscriptVolatileSuffixLength == 0 })

        session.yieldEvent(.replaceFinalTranscript("screen recording randomly stopped testing now"))
        #expect(await waitForMainActorCondition {
            manager.finalizedTranscript == "screen recording randomly stopped testing now"
        })
        manager.typewriterAnimator.commitCurrentAnimation()
        #expect(manager.currentTranscriptVolatileSuffixLength == "testing now".count,
                "Committed text that is corrected to a different length must stay settled")

        await manager.cancelRecording()
    }

    @Test func retiredPreparingStartDoesNotEraseNewerStartOwnership() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let gateA = AsyncGate()
        let gateB = AsyncGate()
        let sessionB = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            if classicProvider.prepareSessionCallCount == 1 {
                await gateA.wait()
            } else {
                await gateB.wait()
            }
            return VoiceProviderPreparation(
                audioFormat: nil,
                modelPath: .cold
            )
        }
        classicProvider.makeSessionHandler = { _, _ in sessionB }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let startA = Task { @MainActor in
            try? await manager.startRecording(source: "take-a")
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 1
        })
        let identityA = manager.currentCaptureTakeIdentity()
        #expect(identityA != nil)

        await manager.cancelRecording()
        #expect(manager.state == .idle)
        #expect(manager.currentCaptureTakeIdentity() == nil)
        #expect(!manager._testOperationInFlight)

        let startB = Task { @MainActor in
            try await manager.startRecording(source: "take-b")
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 2
        })
        let identityB = manager.currentCaptureTakeIdentity()
        #expect(identityB != nil)
        #expect(identityB != identityA)
        #expect(manager._testOperationInFlight)

        await gateA.open()
        await startA.value

        #expect(manager.state == .preparingModel)
        #expect(manager.currentCaptureTakeIdentity() == identityB)
        #expect(manager._testOperationInFlight)
        #expect(sessionB.cancelCallCount == 0)
        #expect(classicProvider.lastContext?.source == "take-b")

        await gateB.open()
        try await startB.value
        #expect(manager.state == .recording)
        #expect(manager.currentCaptureTakeIdentity() == identityB)
        #expect(sessionB.startCallCount == 1)
        #expect(sessionB.cancelCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func failedStartCancellationDrainsBeforeNewPreparingTake() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let cancelEntered = AsyncGate()
        let cancelHold = AsyncGate()
        let gateB = AsyncGate()
        let sessionA = MockVoiceSession()
        sessionA.cancelHandler = {
            await cancelEntered.open()
            await cancelHold.wait()
        }
        let sessionB = MockVoiceSession()
        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.activateAudioSessionError = TestVoiceError("audio session failed")
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            if classicProvider.prepareSessionCallCount > 1 {
                await gateB.wait()
            }
            return VoiceProviderPreparation(
                audioFormat: nil,
                modelPath: .cold
            )
        }
        classicProvider.makeSessionHandler = { _, _ in
            classicProvider.makeSessionCallCount == 1 ? sessionA : sessionB
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let startA = Task { @MainActor in
            try? await manager.startRecording(source: "take-a")
        }
        await cancelEntered.wait()
        let identityA = manager.currentCaptureTakeIdentity()
        #expect(identityA != nil)
        #expect(manager.state == .preparingModel)
        #expect(sessionA.cancelCallCount == 1)

        let cancelA = Task { await manager.cancelRecording(matching: identityA) }
        #expect(await waitForMainActorCondition { manager.state == .processing })
        #expect(manager.ownsCaptureAudioSession)
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
        await cancelHold.open()
        await cancelA.value
        await startA.value
        #expect(manager.state == .idle)
        #expect(manager.currentCaptureTakeIdentity() == nil)
        #expect(!manager._testOperationInFlight)

        systemAccess.activateAudioSessionError = nil
        let startB = Task { @MainActor in
            try await manager.startRecording(source: "take-b")
        }
        #expect(await waitForMainActorCondition {
            manager.state == .preparingModel && classicProvider.prepareSessionCallCount == 2
        })
        let identityB = manager.currentCaptureTakeIdentity()
        #expect(identityB != nil)
        #expect(identityB != identityA)
        #expect(manager._testOperationInFlight)

        #expect(manager.state == .preparingModel)
        #expect(manager.currentCaptureTakeIdentity() == identityB)
        #expect(manager._testOperationInFlight)
        #expect(sessionB.cancelCallCount == 0)
        #expect(classicProvider.lastContext?.source == "take-b")

        await gateB.open()
        try await startB.value
        #expect(manager.state == .recording)
        #expect(manager.currentCaptureTakeIdentity() == identityB)
        #expect(sessionB.startCallCount == 1)
        #expect(sessionB.cancelCallCount == 0)
        await manager.cancelRecording()
    }

    @Test func failedStartCancellationDrainsBeforeNewRecordingTake() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let cancelEntered = AsyncGate()
        let cancelHold = AsyncGate()
        let sessionA = MockVoiceSession()
        sessionA.cancelHandler = {
            await cancelEntered.open()
            await cancelHold.wait()
        }
        let sessionB = MockVoiceSession()
        let systemAccess = MockVoiceInputSystemAccess()
        systemAccess.activateAudioSessionError = TestVoiceError("audio session failed")
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in
            classicProvider.makeSessionCallCount == 1 ? sessionA : sessionB
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: systemAccess
        )
        manager.setEngineSelection(.init(mode: .onDevice))

        let startA = Task { @MainActor in
            try? await manager.startRecording(source: "take-a")
        }
        await cancelEntered.wait()
        let identityA = manager.currentCaptureTakeIdentity()
        #expect(identityA != nil)
        #expect(manager.state == .preparingModel)
        #expect(sessionA.cancelCallCount == 1)

        let cancelA = Task { await manager.cancelRecording(matching: identityA) }
        #expect(await waitForMainActorCondition { manager.state == .processing })
        #expect(manager.ownsCaptureAudioSession)
        #expect(systemAccess.deactivateAudioSessionCallCount == 0)
        await cancelHold.open()
        await cancelA.value
        await startA.value
        #expect(manager.state == .idle)
        #expect(manager.currentCaptureTakeIdentity() == nil)
        #expect(!manager._testOperationInFlight)

        systemAccess.activateAudioSessionError = nil
        try await manager.startRecording(source: "take-b")
        #expect(manager.state == .recording)
        #expect(sessionB.startCallCount == 1)
        #expect(sessionB.cancelCallCount == 0)
        let identityB = manager.currentCaptureTakeIdentity()
        #expect(identityB != nil)
        #expect(identityB != identityA)

        #expect(manager.state == .recording)
        #expect(manager.currentCaptureTakeIdentity() == identityB)
        #expect(sessionB.cancelCallCount == 0)
        #expect(sessionB.startCallCount == 1)

        sessionB.yieldAudioLevel(0.5)
        #expect(await waitForMainActorCondition { manager.voiceSpectrum.level == 0.5 })
        sessionB.yieldEvent(.partialTranscript("keep-b"))
        #expect(await waitForMainActorCondition { manager.volatileTranscript == "keep-b" })

        await manager.cancelRecording()
        #expect(sessionB.cancelCallCount == 1)
        #expect(manager.state == .idle)
    }

    @Test func setServerCredentialsOnlyInvalidatesWhenCredentialsChange() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        manager.setEngineSelection(.init(mode: .remote))

        let credA = ServerCredentials(host: "alpha.test", port: 443, token: "tok-a", name: "alpha")
        let credB = ServerCredentials(host: "beta.test", port: 443, token: "tok-b", name: "beta")
        let connection = serverDictationConnection()
        let baselineInvalidations = serverProvider.invalidateCacheCallCount

        // First set changes nil -> credA: invalidates once.
        _ = manager.activateConversationComposer(
            serverId: "srv-a", sessionId: "chat-1", credentials: credA, connection: connection
        )
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 1)

        // Switching to another chat on the same server (unchanged credentials): no invalidation.
        _ = manager.activateConversationComposer(
            serverId: "srv-a", sessionId: "chat-2", credentials: credA, connection: connection
        )
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 1)

        // Setting identical credentials directly: no invalidation.
        manager.setServerCredentials(credA)
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 1)

        // Changing credentials invalidates immediately (OppiDictationProvider leaves handed-off takes intact).
        manager.setServerCredentials(credB)
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 2)

        // Clearing credentials invalidates once; clearing again does not.
        manager.setServerCredentials(nil)
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 3)
        manager.setServerCredentials(nil)
        #expect(serverProvider.invalidateCacheCallCount == baselineInvalidations + 3)
    }

    @Test func fatalSessionErrorWhilePreparingModelReportsSetupErrorNotBackendDrop() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        serverProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        session.startHandler = {
            // Simulate a fast fatal server dictation_error arriving on session.events
            // while VoiceInputManager is still in .preparingModel (e.g., during audio capture start).
            session.finishEvents(throwing: VoiceInputError.remoteServerError("Server error: upstream down"))
            _ = await waitForMainActorCondition(timeout: .seconds(1)) {
                manager._testHasPendingStartupSessionError || manager.state != .preparingModel
            }
        }
        manager.setEngineSelection(.init(mode: .remote))
        let connection = serverDictationConnection()
        manager.setServerCredentials(ServerCredentials(host: "srv.test", port: 443, token: "t", name: "srv"))
        manager.setServerConnection(connection)

        var interruptedCalls = 0
        let capture = TelemetryCapture()
        var thrownError: Error?
        await capture.run {
            do {
                try await manager.startRecording(
                    keyboardLanguage: "en-US",
                    source: "composer_mic",
                    onInterrupted: { _ in interruptedCalls += 1 }
                )
            } catch {
                thrownError = error
            }
        }

        // Must surface as a setup error with the real remote_error kind, never as
        // a mid-take backend_drop interruption + capture_error + setup cancelled.
        #expect(thrownError is VoiceInputError)
        #expect(interruptedCalls == 0)
        #expect(manager.captureFailure == nil)
        if case .error = manager.state {
            // expected
        } else {
            Issue.record("Expected .error state after preparingModel setup failure, got \(manager.state)")
        }

        let setups = capture.events(named: "app.dictation_setup")
        #expect(setups.count == 1)
        #expect(setups.first?.tags?["status"] == "error")
        #expect(setups.first?.tags?["error_kind"] == "remote_error")
        #expect(capture.events(named: "app.dictation_interrupted").isEmpty)
        #expect(capture.events(named: "app.dictation_capture_error").isEmpty)
    }

    @Test func fatalSessionErrorDuringPreparingModelWinsOverStartCancellationError() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session = MockVoiceSession()
        // Mirrors OppiDictationSession.startAudioCapture aborting with CancellationError
        // once a fatal server error arrives while capture is still starting.
        session.startError = CancellationError()

        let serverProvider = MockVoiceProvider(id: .oppiServer, engine: .serverDictation)
        serverProvider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [serverProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        session.startHandler = {
            session.finishEvents(throwing: VoiceInputError.remoteServerError("Server error: backend offline"))
            _ = await waitForMainActorCondition(timeout: .seconds(1)) {
                manager._testHasPendingStartupSessionError || manager.state != .preparingModel
            }
        }
        manager.setEngineSelection(.init(mode: .remote))
        manager.setServerCredentials(ServerCredentials(host: "srv.test", port: 443, token: "t", name: "srv"))
        manager.setServerConnection(serverDictationConnection())

        let capture = TelemetryCapture()
        var thrownError: Error?
        await capture.run {
            do {
                try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
            } catch {
                thrownError = error
            }
        }

        #expect(thrownError is VoiceInputError)
        let setups = capture.events(named: "app.dictation_setup")
        #expect(setups.count == 1)
        #expect(setups.first?.tags?["status"] == "error")
        #expect(setups.first?.tags?["error_kind"] == "remote_error")
        #expect(capture.events(named: "app.dictation_interrupted").isEmpty)
        #expect(capture.events(named: "app.dictation_capture_error").isEmpty)
    }

    private func resetVoicePreferences() {
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
    }
}

/// Real Apple preparation policy with only the hardware session replaced.
@MainActor
private final class CachedAppleTestProvider: VoiceTranscriptionProvider {
    let apple: AppleOnDeviceVoiceProvider
    var id: VoiceProviderID { apple.id }
    var engine: VoiceInputManager.TranscriptionEngine { apple.engine }
    init(apple: AppleOnDeviceVoiceProvider) { self.apple = apple }
    func invalidateCache() { apple.invalidateCache() }
    func cancelPreparation() { apple.cancelPreparation() }
    func prewarm(context: VoiceProviderContext) async throws { try await apple.prewarm(context: context) }
    func prepareSession(context: VoiceProviderContext) async throws -> VoiceProviderPreparation {
        try await apple.prepareSession(context: context)
    }
    func makeSession(context: VoiceProviderContext, preparation: VoiceProviderPreparation) throws -> any VoiceTranscriptionSession {
        MockVoiceSession()
    }
}

/// Real queue/event boundary and manager route orchestration, without microphone/ASR hardware.
@MainActor
private final class BufferedAnalyzerTestSession: VoiceTranscriptionSession {
    let events: AsyncThrowingStream<VoiceSessionEvent, Error>
    let audioLevels: AsyncStream<VoiceSpectrumFrame>
    let inputs: AnalyzerInputBuffer
    let eventContinuation: AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation
    let levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    var rebuilds = 0
    init() {
        let eventPair = AsyncThrowingStream<VoiceSessionEvent, Error>.makeStream()
        events = eventPair.stream
        eventContinuation = eventPair.continuation
        inputs = AnalyzerInputBuffer(events: eventPair.continuation)
        (audioLevels, levelContinuation) = AsyncStream<VoiceSpectrumFrame>.makeStream()
    }
    func enqueueBuffers(_ count: Int) throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false
        ))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_024))
        pcm.frameLength = 1_024
        for _ in 0..<count where inputs.enqueue(AnalyzerInput(buffer: pcm)) { levelContinuation.yield(.zero) }
    }
    func start() async throws -> VoiceSessionStartTimings {
        VoiceSessionStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }
    func rebuildAudioCapture() async throws { rebuilds += 1; levelContinuation.yield(.zero) }
    func stop() async { inputs.finish(); eventContinuation.finish(); levelContinuation.finish() }
    func cancel() async { inputs.finish(discard: true); eventContinuation.finish(); levelContinuation.finish() }
}

@MainActor @Observable
private final class CaptureFailureTestDraft {
    var text = "Keep draft"
    var prefix: String?
}

@MainActor
private func captureFailureSubviews(_ root: UIView) -> [UIView] {
    [root] + root.subviews.flatMap { captureFailureSubviews($0) }
}

/// A connection whose server advertises dictation (`capabilities.dictationStream`).
@MainActor
private func serverDictationConnection() -> ServerConnection {
    let connection = ServerConnection()
    connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
    return connection
}

/// A draft value the closure-based `ComposerShared` helpers read and write.
private struct DraftValue<Value> {
    let get: () -> Value
    let set: (Value) -> Void
}
