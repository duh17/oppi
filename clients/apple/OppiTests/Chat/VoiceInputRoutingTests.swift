import Foundation
import Testing
@testable import Oppi

@Suite("VoiceInputRouteResolver")
@MainActor
struct VoiceInputRoutingTests {
    @Test func onDeviceKeepsClassicDictationWhenAvailable() async {
        let resolver = VoiceInputRouteResolver { engine, _ in
            engine == .classicDictation || engine == .modernSpeech
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .onDevice),
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )

        #expect(resolved.engine == .classicDictation)
    }

    @Test func onDeviceKeepsModernSpeechWhenAvailable() async {
        let resolver = VoiceInputRouteResolver { engine, _ in
            engine == .modernSpeech
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .onDevice),
            locale: Locale(identifier: "en-US"),
            fallback: .modernSpeech
        )

        #expect(resolved.engine == .modernSpeech)
    }

    @Test func onDeviceFallsBackToClassicDictation() async {
        let resolver = VoiceInputRouteResolver { engine, _ in
            engine == .classicDictation
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .onDevice),
            locale: Locale(identifier: "en-US"),
            fallback: .modernSpeech
        )

        #expect(resolved.engine == .classicDictation)
    }

    @Test func onDeviceKeepsPreferredEngineWhenNeitherEngineIsAvailable() async {
        let resolver = VoiceInputRouteResolver { _, _ in false }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .onDevice),
            locale: Locale(identifier: "zz-ZZ"),
            fallback: .modernSpeech
        )

        #expect(resolved.engine == .modernSpeech)
    }

    @Test func onDeviceCanFallForwardFromClassicToModernSpeech() async {
        let resolver = VoiceInputRouteResolver { engine, _ in
            engine == .modernSpeech
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .onDevice),
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )

        #expect(resolved.engine == .modernSpeech)
    }

    @Test func remoteModeDoesNotProbeOnDeviceCapabilities() async {
        var probeCount = 0
        let resolver = VoiceInputRouteResolver { _, _ in
            probeCount += 1
            return true
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .remote),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .modernSpeech
        )

        #expect(resolved.engine == .serverDictation)
        #expect(probeCount == 0)
    }

    /// Engine Server while the server's dictation backend is not ready:
    /// on-device dictation takes the recording.
    @Test func serverModeFallsBackOnDeviceWithoutServerDictation() async {
        let resolver = VoiceInputRouteResolver { engine, _ in
            engine == .classicDictation
        }

        let resolved = await resolver.resolveRoute(
            selection: .init(mode: .remote),
            serverDictationAvailable: false,
            locale: Locale(identifier: "en-US"),
            fallback: .modernSpeech
        )

        #expect(resolved.engine == .classicDictation)
    }
}

/// Every (engine, model, server dictation, Cohere gate) combination: Server only while the
/// server dictates; otherwise the chosen model, with Cohere dropping to Apple when a gate fails.
@Suite("Dictation route per selection")
@MainActor
struct DictationRouteSelectionTests {
    private typealias Selection = AppPreferences.Voice.DictationEngineSelection

    private enum Gate: CaseIterable {
        case pass, platform, device, notReady, locale, memory, thermal

        var reason: CohereFallbackReason? {
            switch self {
            case .pass: nil
            case .platform: .platformDisabled
            case .device: .deviceUnsupported
            case .notReady: .modelNotReady
            case .locale: .localeUnsupported
            case .memory: .insufficientMemory
            case .thermal: .thermal
            }
        }

        var locale: Locale { Locale(identifier: self == .locale ? "zh-Hant-TW" : "en-US") }

        @MainActor var gates: CohereRoutingGates {
            CohereRoutingGates(
                isPlatformEnabled: { self != .platform },
                isDeviceSupported: { self != .device },
                isModelReady: { self != .notReady },
                availableMemoryBytes: { self == .memory ? 0 : 4_000_000_000 },
                thermalState: { self == .thermal ? .serious : .nominal }
            )
        }
    }

    private func resolve(_ selection: Selection, server: Bool, gate: Gate) async -> VoiceRouteResolution {
        await VoiceInputRouteResolver(cohereGates: gate.gates) { engine, _ in engine == .classicDictation }
            .resolveRoute(selection: selection, serverDictationAvailable: server, locale: gate.locale, fallback: .classicDictation)
    }

    @Test func everyCombinationRoutesAsTheSelectionSays() async {
        for mode in AppPreferences.Voice.EngineMode.allCases {
            for model in AppPreferences.Voice.OnDeviceModel.allCases {
                for server in [true, false] {
                    for gate in Gate.allCases {
                        let resolved = await resolve(Selection(mode: mode, onDeviceModel: model), server: server, gate: gate)
                        let expected: VoiceRouteResolution = if mode == .remote && server {
                            VoiceRouteResolution(engine: .serverDictation)
                        } else if model == .apple {
                            VoiceRouteResolution(engine: .classicDictation)
                        } else if let reason = gate.reason {
                            VoiceRouteResolution(engine: .classicDictation, cohereFallbackReason: reason)
                        } else {
                            VoiceRouteResolution(engine: .cohere)
                        }
                        #expect(resolved == expected, "\(mode) \(model) server=\(server) gate=\(gate)")
                    }
                }
            }
        }
    }

    /// Engine Server on a server without dictation takes the chosen on-device model, not Apple.
    @Test func serverWithoutDictationUsesTheChosenCohereModel() async {
        let resolved = await resolve(Selection(mode: .remote, onDeviceModel: .cohereNano), server: false, gate: .pass)
        #expect(resolved == VoiceRouteResolution(engine: .cohere))
    }

    /// ...and the per-take gates still drop it to Apple.
    @Test func serverWithoutDictationStillDropsToAppleWhenCohereCannotRun() async {
        for gate in Gate.allCases where gate != .pass {
            let resolved = await resolve(Selection(mode: .remote, onDeviceModel: .cohereNano), server: false, gate: gate)
            #expect(resolved == VoiceRouteResolution(engine: .classicDictation, cohereFallbackReason: gate.reason), "\(gate)")
        }
    }
}

/// The stored dictation choice decides whether audio leaves the phone and which model
/// dictates. A new install has no stored value and must stay on-device with Apple; every
/// existing choice must survive this build without a launch migration.
@Suite("AppPreferences.Voice engine selection", .serialized)
@MainActor
struct VoiceEngineSelectionPreferenceTests {
    private typealias Selection = AppPreferences.Voice.DictationEngineSelection
    private let engineKey = AppPreferenceStore.Voice.engineModeKey
    private let modelKey = AppPreferenceStore.Voice.onDeviceModelKey

    private func withStored(engine: String?, model: String? = nil, _ body: () -> Void) {
        let originals = [engineKey, modelKey].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer {
            for (key, value) in originals {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        for (key, value) in [(engineKey, engine), (modelKey, model)] {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        body()
    }

    @Test func newInstallDictatesOnDeviceWithApple() {
        withStored(engine: nil) {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .apple))
            #expect(VoiceInputManager().engineSelection == Selection(mode: .onDevice, onDeviceModel: .apple))
        }
    }

    @Test func storedServerChoiceIsKept() {
        withStored(engine: "remote") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .remote, onDeviceModel: .apple))
            #expect(VoiceInputManager().engineSelection.mode == .remote)
        }
    }

    @Test func storedOnDeviceChoiceIsApple() {
        withStored(engine: "onDevice") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .apple))
        }
    }

    /// The old third engine "On-device (Cohere)" reads as On-device with Cohere Nano, and the
    /// manager a take starts from picks it up.
    @Test func storedCohereChoiceIsOnDeviceCohereNano() {
        withStored(engine: "cohere") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .cohereNano))
            #expect(VoiceInputManager().engineSelection == Selection(mode: .onDevice, onDeviceModel: .cohereNano))
        }
        // Only an older build writes `cohere`, so it is the newer choice beside a stored model.
        withStored(engine: "cohere", model: "apple") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .cohereNano))
        }
    }

    /// `auto` was only written when someone picked "Automatic" (server when connected,
    /// else on-device), so it stays Server rather than becoming the new-install default.
    @Test func storedAutomaticChoiceStaysServer() {
        withStored(engine: "auto") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .remote, onDeviceModel: .apple))
        }
    }

    /// A model a newer build knows (a downgrade) reads as Apple; the engine is kept.
    @Test func unknownStoredModelReadsAsApple() {
        withStored(engine: "remote", model: "cohere2B") {
            #expect(AppPreferences.Voice.engineSelection == Selection(mode: .remote, onDeviceModel: .apple))
        }
    }

    /// `cohere` copied onto a Mac reads the same, but the Mac cannot run Cohere: the take
    /// routes to Apple and Settings names Apple.
    @Test func storedCohereOnAMacDictatesWithApple() async {
        var selection: Selection?
        var shown: String?
        withStored(engine: "cohere") {
            selection = AppPreferences.Voice.engineSelection
            shown = SettingsVoiceViewController.dictatingEngineName(
                serverDictation: false,
                modelStore: .preview(state: .ready(bytes: CohereModelCatalog.nano.expectedConvertedBytes)),
                showsCohere: false
            )
        }
        #expect(selection == Selection(mode: .onDevice, onDeviceModel: .cohereNano))
        #expect(shown == "Apple")
        let mac = CohereRoutingGates(
            isPlatformEnabled: { false },
            isDeviceSupported: { false },
            isModelReady: { false },
            availableMemoryBytes: { 0 },
            thermalState: { .nominal }
        )
        let resolved = await VoiceInputRouteResolver(cohereGates: mac) { engine, _ in engine == .classicDictation }
            .resolveRoute(selection: Selection(mode: .onDevice, onDeviceModel: .cohereNano), fallback: .classicDictation)
        #expect(resolved == VoiceRouteResolution(engine: .classicDictation, cohereFallbackReason: .platformDisabled))
    }

    /// Writing a selection writes both keys, replacing any legacy value.
    @Test func setterWritesTheNewPair() {
        withStored(engine: "cohere") {
            AppPreferences.Voice.setEngineSelection(Selection(mode: .remote, onDeviceModel: .cohereNano))
            #expect(UserDefaults.standard.string(forKey: engineKey) == "remote")
            #expect(UserDefaults.standard.string(forKey: modelKey) == "cohereNano")
            AppPreferences.Voice.setEngineSelection(Selection(mode: .onDevice, onDeviceModel: .apple))
            #expect(UserDefaults.standard.string(forKey: engineKey) == "onDevice")
            #expect(UserDefaults.standard.string(forKey: modelKey) == "apple")
        }
    }
}
