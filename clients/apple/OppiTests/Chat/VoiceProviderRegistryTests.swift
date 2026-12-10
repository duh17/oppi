import Testing
@testable import Oppi

@Suite("VoiceProviderRegistry")
@MainActor
struct VoiceProviderRegistryTests {
    @Test func defaultRegistryIncludesOnDeviceProviders() {
        let registry = VoiceProviderRegistry.makeDefault()

        #expect(registry.provider(for: .classicDictation)?.id == .appleClassicDictation)
        #expect(registry.provider(for: .modernSpeech)?.id == .appleModernSpeech)
        #expect(registry.provider(for: .serverDictation)?.id == .oppiServer)
        if PlatformCapabilities.cohereDictation {
            #expect(registry.provider(for: .cohere)?.id == .cohere)
        } else {
            #expect(registry.provider(for: .cohere) == nil)
        }
    }

    @Test func registryOmitsCohereWhenDisabledForPlatform() {
        let registry = VoiceProviderRegistry.makeDefault(includeCohere: false)

        #expect(registry.provider(for: .classicDictation)?.id == .appleClassicDictation)
        #expect(registry.provider(for: .modernSpeech)?.id == .appleModernSpeech)
        #expect(registry.provider(for: .serverDictation)?.id == .oppiServer)
        #expect(registry.provider(for: .cohere) == nil)
    }
}
