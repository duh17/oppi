import Foundation
import Testing
@testable import Oppi
import DictationCore

@Suite("VoiceSpectrumSmoother")
struct VoiceSpectrumSmootherTests {
    @Test func thirtyAndSixtyHzAgreeOnAttackAndReleaseForEachBand() {
        let input = DictationLevelFrame(level: 0.7, bands: SIMD8(0.2, 0.4, 0.6, 0.8, 1, 0, 0, 0), flux: 25)
        var at30 = VoiceSpectrumSmoother()
        var at60 = VoiceSpectrumSmoother()
        for raw in [input, .zero] {
            for _ in 0..<12 { _ = at30.step(raw: raw, dt: 1.0 / 30) }
            for _ in 0..<24 { _ = at60.step(raw: raw, dt: 1.0 / 60) }
            for k in 0..<8 { #expect(abs(at30.current.bands[k] - at60.current.bands[k]) < 1e-6) }
            #expect(abs(at30.current.flux - at60.current.flux) < 1e-5)
        }
    }

    @Test func attackReleaseAndSilenceAreIndependentOfRMS() {
        var smoother = VoiceSpectrumSmoother()
        var input = DictationLevelFrame(bands: SIMD8(1, 0, 0, 0, 0, 0, 0, 0))
        let attack = smoother.step(raw: input, dt: 0.040)
        #expect(abs(attack.bands[0] - Float(1 - exp(-1.0))) < 1e-6)
        #expect(attack.bands[1] == 0)
        input.bands = .zero
        let release = smoother.step(raw: input, dt: 0.180)
        #expect(abs(release.bands[0] - attack.bands[0] * Float(exp(-1.0))) < 1e-6)
        #expect(smoother.step(raw: input, dt: 2).bands[0] < 0.00001)
        smoother.reset()
        #expect(smoother.current == .zero)
    }

    @Test func malformedInputsStayFiniteAndUnusedLanesStayZero() {
        var smoother = VoiceSpectrumSmoother()
        let result = smoother.step(raw: DictationLevelFrame(level: .nan,
            bands: SIMD8(.nan, .infinity, -2, 3, 0.2, 1, 1, 1), flux: .infinity), dt: 0.1)
        for k in 0..<8 { #expect(result.bands[k].isFinite && result.bands[k] >= 0 && result.bands[k] <= 1) }
        #expect(result.bands[5] == 0 && result.bands[6] == 0 && result.bands[7] == 0)
        #expect(result.flux == 0)
    }
}

@Suite("VoiceLevelSmoother")
struct VoiceLevelSmootherTests {
    @Test func outputStaysFiniteAndBounded() {
        var smoother = VoiceLevelSmoother()
        for raw: Float in [-2, 0, 0.02, 0.16, 0.9, 4, .nan] {
            let value = smoother.step(raw: raw, dt: 1.0 / 60)
            #expect(value.isFinite && value >= 0 && value <= 1)
        }
    }
    @Test func thirtyAndSixtyFpsAgreeAfterTheSameElapsedTime() {
        var at30 = VoiceLevelSmoother()
        var at60 = VoiceLevelSmoother()
        for _ in 0..<12 { _ = at30.step(raw: 0.85, dt: 1.0 / 30) }
        for _ in 0..<24 { _ = at60.step(raw: 0.85, dt: 1.0 / 60) }
        #expect(abs(at30.current - at60.current) < 1e-6)
    }
    @Test func quietSpeechSurvivesTheNoiseFloor() {
        var smoother = VoiceLevelSmoother()
        let value = smoother.step(raw: 0.16, dt: 0.5)
        #expect(value > 0.08 && value < 0.16)
    }
}

@Suite("OrbDisplayPolicy")
struct OrbDisplayPolicyTests {
    @Test func prefersSixtyUnlessConstrained() {
        #expect(OrbDisplayPolicy.preferredFramesPerSecond(isLowPowerModeEnabled: false, thermalState: .nominal) == 60)
        #expect(OrbDisplayPolicy.preferredFramesPerSecond(isLowPowerModeEnabled: true, thermalState: .nominal) == 30)
        #expect(OrbDisplayPolicy.preferredFramesPerSecond(isLowPowerModeEnabled: false, thermalState: .serious) == 30)
        #expect(OrbDisplayPolicy.preferredFramesPerSecond(isLowPowerModeEnabled: false, thermalState: .critical) == 30)
    }
}

@Suite("ThinkingOrbAttribution")
struct ThinkingOrbAttributionTests {
    @Test func noticeIncludesBothCopyrightsAndAdaptation() {
        #expect(ThinkingOrbAttribution.licenseText.contains("Haplo LLC"))
        #expect(ThinkingOrbAttribution.licenseText.contains("Jakub Antalik"))
        #expect(ThinkingOrbAttribution.licenseText.contains("MIT License"))
        #expect(ThinkingOrbAttribution.summary.contains("Metal"))
        #expect(ThinkingOrbAttribution.originalDesignURLString == "https://github.com/Jakubantalik/thinking-orbs")
        #expect(ThinkingOrbAttribution.swiftPortURLString == "https://github.com/haplollc/ThinkingOrbs")
    }
}
