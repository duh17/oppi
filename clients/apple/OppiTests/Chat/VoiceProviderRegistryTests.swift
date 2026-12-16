import DictationCore
import Testing
@testable import Oppi

@Suite("VoiceProviderRegistry")
@MainActor
struct VoiceProviderRegistryTests {
    @Test func defaultRegistryIncludesOnDeviceProviders() throws {
        let registry = VoiceProviderRegistry.makeDefault()

        let classic = try #require(registry.provider(for: .classicDictation))
        let modern = try #require(registry.provider(for: .modernSpeech))
        let server = try #require(registry.provider(for: .serverDictation))
        #expect(classic.id == .appleClassicDictation)
        #expect(classic.capabilities.onDevice)
        #expect(classic.capabilities.vocabulary)
        #expect(modern.id == .appleModernSpeech)
        #expect(modern.capabilities.onDevice)
        #expect(server.id == .oppiServer)
        #expect(!server.capabilities.onDevice)
        #expect(server.capabilities.finalPass)
        #expect(registry.engine(for: .oppiServer) === server)
        if PlatformCapabilities.cohereDictation {
            let cohere = try #require(registry.provider(for: .cohere))
            #expect(cohere.id == .cohere)
            #expect(cohere.capabilities.onDevice)
            #expect(cohere.capabilities.pausePass)
            #expect(cohere.capabilities.finalPass)
            #expect(cohere.capabilities.lateVocabulary)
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
