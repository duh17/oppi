import AVFoundation
import Foundation
import Testing
@testable import Oppi

#if os(iOS)
/// The internal capture-mode comparison: what each mode asks of the audio session and of
/// the microphone's engine, and how a take's mode and the system's microphone mode reach
/// telemetry. `raw` is the path every take recorded through before it existed.
@Suite("Dictation capture mode")
struct DictationCaptureModeTests {
    typealias Mode = AppPreferenceStore.DictationCapture.Mode

    @Test(arguments: Mode.allCases)
    @MainActor
    func eachModeConfiguresTheSessionItRecordsIn(mode: Mode) throws {
        var categories: [(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)] = []
        var activations: [Bool] = []
        let fallback = try VoiceInputSystemAccess.configureAndActivate(
            captureMode: mode,
            setCategory: { category, sessionMode, options in
                categories.append((category, sessionMode, options))
            },
            setActive: { active, _ in activations.append(active) }
        )

        #expect(!fallback)
        #expect(activations == [true])
        #expect(categories.count == 1)
        #expect(categories.first?.0 == .playAndRecord)
        #expect(categories.first?.1 == mode.sessionMode)
        // The route plan is the same for every mode: HFP input while background audio ducks.
        #expect(categories.first?.2 == [.allowBluetoothHFP, .mixWithOthers, .duckOthers])
    }

    @Test(arguments: Mode.allCases)
    @MainActor
    func builtInFallbackKeepsItsMeasurementSessionInEveryMode(mode: Mode) throws {
        var modes: [AVAudioSession.Mode] = []
        let fallback = try VoiceInputSystemAccess.configureAndActivate(
            captureMode: mode,
            preferBuiltIn: true,
            setCategory: { _, sessionMode, options in
                modes.append(sessionMode)
                #expect(options == [.mixWithOthers, .duckOthers])
            },
            setActive: { _, _ in }
        )

        #expect(fallback)
        #expect(modes == [.measurement])
    }

    /// A failed first activation retries as `.measurement`, and that retry is the
    /// unprocessed built-in path, so it keeps the mode every mode's fallback records in.
    @Test @MainActor
    func failedVoiceModeRetriesInMeasurement() throws {
        var modes: [AVAudioSession.Mode] = []
        var activations = 0
        let fallback = try VoiceInputSystemAccess.configureAndActivate(
            captureMode: .voiceProcessing,
            setCategory: { _, sessionMode, _ in modes.append(sessionMode) },
            setActive: { active, _ in
                guard active else { return }
                activations += 1
                if activations == 1 { throw TestVoiceError("no input") }
            }
        )

        #expect(fallback)
        #expect(modes == [.voiceChat, .measurement])
    }

    @Test(arguments: zip(
        [AVCaptureDevice.MicrophoneMode.standard, .wideSpectrum, .voiceIsolation],
        [TelemetryTag.MicrophoneMode.standard, .wideSpectrum, .voiceIsolation]
    ))
    func microphoneModeReachesTelemetryInTheCatalogsVocabulary(
        microphoneMode: AVCaptureDevice.MicrophoneMode,
        expected: TelemetryTag.MicrophoneMode
    ) {
        #expect(DictationAudioCapture.microphoneModeTag(microphoneMode) == expected)
    }

    /// A release build never records with a mode a dev build stored on the same device:
    /// only an internal build reads the value the internal-only row writes.
    @Test func aStoredCaptureModeOnlyAppliesToAnInternalBuild() throws {
        let suite = "dictationCaptureReleaseGateTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Mode.voiceProcessingIsolation.rawValue, forKey: AppPreferenceStore.DictationCapture.modeKey)

        #expect(AppPreferences.DictationCapture.mode(telemetryMode: .public, defaults: defaults) == .raw)
        #expect(
            AppPreferences.DictationCapture.mode(telemetryMode: .internalDiagnostics, defaults: defaults)
                == .voiceProcessingIsolation
        )
    }

    /// Nothing stored, or something a newer build wrote, records as `raw`: a take never
    /// changes capture because of a value this build does not understand.
    @Test func anUntouchedOrUnknownModeRecordsRaw() throws {
        let defaults = try #require(UserDefaults(suiteName: "dictationCaptureModeTests"))
        defaults.removePersistentDomain(forName: "dictationCaptureModeTests")
        #expect(AppPreferenceStore.DictationCapture.mode(in: defaults) == .raw)

        for mode in Mode.allCases {
            defaults.set(mode.rawValue, forKey: AppPreferenceStore.DictationCapture.modeKey)
            #expect(AppPreferenceStore.DictationCapture.mode(in: defaults) == mode)
        }

        defaults.set("wide_band_magic", forKey: AppPreferenceStore.DictationCapture.modeKey)
        #expect(AppPreferenceStore.DictationCapture.mode(in: defaults) == .raw)
        defaults.removePersistentDomain(forName: "dictationCaptureModeTests")
    }
}
#endif
