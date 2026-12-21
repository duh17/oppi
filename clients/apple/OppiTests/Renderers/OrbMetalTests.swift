import Foundation
import Metal
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Oppi
import DictationCore

@Suite("OrbMetalRenderer")
struct OrbMetalRendererTests {
    @Test func offscreenEncodeCompletesOnTheGPU() throws {
        let built = OrbMetalRenderer.make()
        guard let renderer = built.renderer else {
            Issue.record("Metal unavailable: \(built.unavailableReason ?? "unknown")")
            return
        }
        let design = OrbSizeClass.workingCompact.designSize
        let frame = OrbGeometry.frame(
            style: .working,
            sizeClass: .workingCompact,
            size: design,
            geometryTime: 0.6
        )
        guard let texture = renderer.makeOffscreenTexture(width: 48, height: 48, renderTarget: true) else {
            Issue.record("failed to allocate offscreen texture")
            return
        }
        let cost = renderer.encodeOffscreen(
            dots: frame.dots,
            designSize: design,
            texture: texture,
            tint: .darkFallback,
            waitUntilCompleted: true
        )
        #expect(cost.submitted)
        #expect(cost.completed)
        #expect(cost.status == .completed)
        #expect(renderer.inFlightCount == 0)
        #expect(renderer.freeSlotCount == OrbMetalRenderer.ringSize)
    }

    @Test func injectedEncodeFailureReleasesTheRingSlot() throws {
        let built = OrbMetalRenderer.make()
        guard let renderer = built.renderer else {
            Issue.record("Metal unavailable: \(built.unavailableReason ?? "unknown")")
            return
        }
        let design = OrbSizeClass.workingCompact.designSize
        let frame = OrbGeometry.frame(
            style: .working,
            sizeClass: .workingCompact,
            size: design,
            geometryTime: 0.4
        )
        guard let texture = renderer.makeOffscreenTexture(width: 32, height: 32, renderTarget: true) else {
            Issue.record("failed to allocate offscreen texture")
            return
        }
        let before = renderer.freeSlotCount
        renderer.encodeFault = .nilEncoder
        let cost = renderer.encodeOffscreen(
            dots: frame.dots,
            designSize: design,
            texture: texture,
            tint: .darkFallback,
            waitUntilCompleted: false
        )
        #expect(!cost.submitted)
        #expect(!cost.completed)
        #expect(cost.errorDescription == "makeRenderCommandEncoder returned nil")
        #expect(renderer.freeSlotCount == before)
        #expect(renderer.inFlightCount == 0)

        renderer.encodeFault = .none
        let recovered = renderer.encodeOffscreen(
            dots: frame.dots,
            designSize: design,
            texture: texture,
            tint: .darkFallback,
            waitUntilCompleted: true
        )
        #expect(recovered.submitted)
        #expect(recovered.completed)
        #expect(renderer.freeSlotCount == before)
    }
}

@Suite("Orb pixel motion")
struct OrbPixelMotionTests {
    @Test func voiceOnVersusQuietAtIdenticalPhaseChangesPixels() throws {
        let built = OrbMetalRenderer.make()
        guard let renderer = built.renderer else {
            Issue.record("Metal unavailable: \(built.unavailableReason ?? "unknown")")
            return
        }
        var smoother = VoiceSpectrumSmoother()
        var voice = DictationLevelFrame.zero
        let input = DictationLevelFrame(level: 0.2, bands: SIMD8(0.8, 0.2, 0, 0, 0.2, 0, 0, 0))
        for _ in 0..<60 {
            voice = smoother.step(raw: input, dt: 1.0 / 60.0)
        }
        for style in [OrbStyle.composing, .breathing] {
            for sizeClass in [OrbSizeClass.dictationExpanded, .dictationStandard] {
                let size = sizeClass.designSize
                let speed = OrbPresets.resolve(style, sizeClass).speed
                let t0 = 0.7 * speed
                let quiet0 = try renderOrbPixels(
                    renderer: renderer,
                    style: style,
                    sizeClass: sizeClass,
                    size: size,
                    geometryTime: t0,
                    voiceSpectrum: .zero
                )
                let quiet1 = try renderOrbPixels(
                    renderer: renderer,
                    style: style,
                    sizeClass: sizeClass,
                    size: size,
                    geometryTime: 1.7 * speed,
                    voiceSpectrum: .zero
                )
                let speaking = try renderOrbPixels(
                    renderer: renderer,
                    style: style,
                    sizeClass: sizeClass,
                    size: size,
                    geometryTime: t0,
                    voiceSpectrum: voice
                )
                let idleChanged = quiet0.changedCount(vs: quiet1, minChannelDelta: 40)
                let voiceChanged = quiet0.changedCount(vs: speaking, minChannelDelta: 40)
                print(
                    "pixels \(style.rawValue) \(Int(size))pt@3x idleChanged=\(idleChanged) identical-phase voiceChanged=\(voiceChanged) opaque=\(quiet0.opaqueCount())/\(speaking.opaqueCount())"
                )
                if style == .composing {
                    #expect(idleChanged > 0 && idleChanged < voiceChanged,
                            "Composing's calm sea must be visible but gentler than speech: idle=\(idleChanged), voice=\(voiceChanged)")
                } else {
                    #expect(idleChanged == 0,
                            "Breathing stays quiet: \(Int(size))pt idle changed \(idleChanged)px")
                }
                #expect(
                    voiceChanged >= 180,
                    "\(style.rawValue) \(Int(size))pt modest voice changed \(voiceChanged)px"
                )
                #expect(quiet0.opaqueCount() > 40)
                #expect(quiet1.opaqueCount() > 40)
                #expect(speaking.opaqueCount() > 40)
            }
        }
    }

    @Test func lightBackgroundComposingOrbKeepsThemeColor() throws {
        let built = OrbMetalRenderer.make()
        guard let renderer = built.renderer else {
            Issue.record("Metal unavailable: \(built.unavailableReason ?? "unknown")")
            return
        }
        let lightTint = OrbTint(red: 0.400, green: 0.365, blue: 0.325, isDark: false)
        let lightPalette = OrbPalette(accents: [
            SIMD3(0.161, 0.400, 0.659),
            SIMD3(0.094, 0.424, 0.459),
            SIMD3(0.416, 0.361, 0.565),
            SIMD3(0.659, 0.298, 0.082),
        ])
        let shot = try renderOrbPixels(
            renderer: renderer,
            style: .composing,
            sizeClass: .dictationStandard,
            size: 44,
            geometryTime: 0.6,
            voiceSpectrum: .zero,
            tint: lightTint,
            palette: lightPalette
        )
        let stats = shot.opaqueColorStats()
        #expect(stats.count > 40)
        #expect(
            stats.luma > 0.22,
            "Light composing orb went black: luma=\(stats.luma) chroma=\(stats.chroma)"
        )
        #expect(stats.chroma > 0.08, "Light composing orb lost theme color: chroma=\(stats.chroma)")
    }
}

@Suite("Mic button orb layout")
@MainActor
struct MicButtonOrbLayoutTests {
    @Test func composingOrbHasNoLanguageOrCloudOverlay() {
        withRestoredDictationStyle {
            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.composing)
            let chrome = MicButtonChromeView()
            chrome.frame = CGRect(x: 0, y: 0, width: 80, height: 80)
            chrome.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.4),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            chrome.layoutIfNeeded()
            #expect(!allLabels(in: chrome).contains { !$0.isHidden && $0.text == "EN" })
            #expect(firstSubview(of: chrome, type: UIImageView.self)?.isHidden != false
                || firstSubview(of: chrome, type: UIImageView.self)?.image == nil)
        }
    }

    @Test func recordingForwardsLiveAudioIntoTheOrbHost() {
        withRestoredDictationStyle {
            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.composing)
            let chrome = MicButtonChromeView()
            chrome.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.42, bands: SIMD8(0.8, 0, 0.3, 0, 0.4, 0, 0, 0)),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            let orb = firstSubview(of: chrome, type: OrbMetalView.self)
            #expect(orb?.isHidden == false)
            #expect(orb?.voiceSpectrum == DictationLevelFrame(level: 0.42, bands: SIMD8(0.8, 0, 0.3, 0, 0.4, 0, 0, 0)))
            let palette = ThemeRuntimeState.currentPalette()
            #expect(orb?.accentUIColors == [palette.blue, palette.cyan, palette.purple, palette.orange])

            chrome.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.18),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            #expect(orb?.voiceSpectrum.level == 0.18)
        }
    }

    @Test func preparingDoesNotFeedVoiceIntoTheOrb() {
        withRestoredDictationStyle {
            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.composing)
            let chrome = MicButtonChromeView()
            chrome.apply(
                isRecording: false,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.9, bands: .one),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false,
                isPreparing: true
            )
            let orb = firstSubview(of: chrome, type: OrbMetalView.self)
            #expect(orb?.isHidden == false)
            #expect(orb?.voiceSpectrum == .zero)
            #expect(chrome.intrinsicContentSize == CGSize(width: 44, height: 44))
            let labels = allLabels(in: chrome).filter { !$0.isHidden }
            #expect(!labels.contains { $0.text == "EN" })
        }
    }

    @Test func uikitChromeKeepsHitTargetAndDoesNotGrow() {
        let chrome = MicButtonChromeView()
        chrome.apply(
            isRecording: true,
            isProcessing: false,
            voiceSpectrum: DictationLevelFrame(level: 0.4),
            languageLabel: "EN",
            accentColor: .systemBlue,
            engineBadge: .onDevice,
            diameter: 44,
            animated: false
        )
        #expect(chrome.intrinsicContentSize == CGSize(width: 44, height: 44))
        chrome.apply(
            isRecording: true,
            isProcessing: false,
            voiceSpectrum: DictationLevelFrame(level: 1),
            languageLabel: "EN",
            accentColor: .systemBlue,
            engineBadge: .onDevice,
            diameter: 32,
            animated: false
        )
        #expect(chrome.intrinsicContentSize == CGSize(width: 32, height: 32))
    }

    @Test func orbListeningRemovesTheBackgroundDiscAndLegacyKeepsIt() {
        withRestoredDictationStyle {
            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.composing)
            let composing = MicButtonChromeView()
            composing.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            composing.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.3),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            composing.layoutIfNeeded()
            #expect(micFillIsClear(composing))

            composing.apply(
                isRecording: false,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.9),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false,
                isPreparing: true
            )
            composing.layoutIfNeeded()
            #expect(micFillIsClear(composing))
            #expect(composing.intrinsicContentSize == CGSize(width: 44, height: 44))

            composing.apply(
                isRecording: false,
                isProcessing: false,
                voiceSpectrum: .zero,
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            composing.layoutIfNeeded()
            #expect(!micFillIsClear(composing))

            composing.apply(
                isRecording: false,
                isProcessing: true,
                voiceSpectrum: .zero,
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            composing.layoutIfNeeded()
            #expect(!micFillIsClear(composing))

            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.breathing)
            composing.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.2),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 32,
                animated: false
            )
            composing.layoutIfNeeded()
            #expect(micFillIsClear(composing))
            #expect(composing.intrinsicContentSize == CGSize(width: 32, height: 32))

            AppPreferenceStore.Appearance.setDictationIndicatorStyle(.ring)
            composing.apply(
                isRecording: true,
                isProcessing: false,
                voiceSpectrum: DictationLevelFrame(level: 0.4),
                languageLabel: "EN",
                accentColor: .systemBlue,
                engineBadge: .onDevice,
                diameter: 44,
                animated: false
            )
            composing.layoutIfNeeded()
            #expect(!micFillIsClear(composing))
        }
    }

}

@Suite("Working indicator metal size")
@MainActor
struct WorkingIndicatorMetalSizeTests {
    @Test func nativeMetalStyleKeepsTheTwentyPointSpinner() {
        let key = AppPreferenceStore.Appearance.spinnerStyleKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        AppPreferenceStore.Appearance.setSpinnerStyle(.working)
        let view = WorkingIndicatorTimelineRowConfiguration(
            modelId: nil,
            surface: nil
        ).makeContentView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let metal = firstSubview(of: view, type: OrbMetalView.self)
        #expect(metal != nil)
        #expect(metal?.bounds.size == CGSize(width: 20, height: 20))
        #expect(metal?.isHidden == false)
        let palette = ThemeRuntimeState.currentPalette()
        #expect(metal?.accentUIColors == [palette.blue, palette.cyan, palette.purple, palette.orange])
    }

    @Test func extensionHiddenIndicatorHidesTheMetalOrb() {
        let key = AppPreferenceStore.Appearance.spinnerStyleKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        AppPreferenceStore.Appearance.setSpinnerStyle(.working)
        let surface = SessionExtensionSurface()
        surface.replace(with: ExtensionSurfaceState(working: ExtensionWorkingState(
            message: "Waiting for tools",
            indicator: ExtensionUIWorkingIndicator(frames: [], intervalMs: nil)
        )))
        let view = WorkingIndicatorTimelineRowConfiguration(
            modelId: nil,
            surface: surface
        ).makeContentView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let metal = firstSubview(of: view, type: OrbMetalView.self)
        #expect(metal?.isHidden == true)
    }
}

private func firstSubview<T: UIView>(of root: UIView, type: T.Type) -> T? {
    if let match = root as? T { return match }
    for child in root.subviews {
        if let match = firstSubview(of: child, type: type) { return match }
    }
    return nil
}

private func allLabels(in root: UIView) -> [UILabel] {
    var labels: [UILabel] = []
    if let label = root as? UILabel { labels.append(label) }
    for child in root.subviews {
        labels.append(contentsOf: allLabels(in: child))
    }
    return labels
}

private enum TestHostError: Error, CustomStringConvertible {
    case missingScene
    case timeout(String)

    var description: String {
        switch self {
        case .missingScene: "missing scene"
        case .timeout(let detail): detail
        }
    }
}

private func micFillView(in chrome: MicButtonChromeView) -> UIView? {
    chrome.subviews.first { view in
        !(view is OrbMetalView)
            && !(view is UIImageView)
            && !(view is UILabel)
            && !(view is UIActivityIndicatorView)
    }
}

private func micFillIsClear(_ chrome: MicButtonChromeView) -> Bool {
    guard let fill = micFillView(in: chrome) else { return false }
    if fill.isHidden { return true }
    var alpha: CGFloat = 1
    fill.backgroundColor?.getRed(nil, green: nil, blue: nil, alpha: &alpha)
    return alpha < 0.02
}

private func withRestoredDictationStyle(_ body: () throws -> Void) rethrows {
    let key = AppPreferenceStore.Appearance.dictationIndicatorStyleKey
    let original = UserDefaults.standard.object(forKey: key)
    defer {
        if let original {
            UserDefaults.standard.set(original, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    try body()
}

private struct OrbOpaqueColorStats {
    var count: Int
    var luma: Double
    var chroma: Double
}

private struct OrbPixelShot {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    func opaqueCount(minAlpha: UInt8 = 24) -> Int {
        var count = 0
        var index = 3
        while index < bytes.count {
            if bytes[index] >= minAlpha { count += 1 }
            index += 4
        }
        return count
    }

    func opaqueColorStats(minAlpha: UInt8 = 24) -> OrbOpaqueColorStats {
        var count = 0
        var lumaSum = 0.0
        var chromaSum = 0.0
        var index = 0
        while index + 3 < bytes.count {
            let alpha = bytes[index + 3]
            if alpha >= minAlpha {
                let blue = Double(bytes[index]) / 255
                let green = Double(bytes[index + 1]) / 255
                let red = Double(bytes[index + 2]) / 255
                let maxC = max(red, green, blue)
                let minC = min(red, green, blue)
                lumaSum += 0.2126 * red + 0.7152 * green + 0.0722 * blue
                chromaSum += maxC - minC
                count += 1
            }
            index += 4
        }
        let denom = Double(max(count, 1))
        return OrbOpaqueColorStats(count: count, luma: lumaSum / denom, chroma: chromaSum / denom)
    }

    func changedCount(vs other: Self, minChannelDelta: Int) -> Int {
        let count = min(bytes.count, other.bytes.count)
        var changed = 0
        var index = 0
        while index < count {
            let delta = max(
                abs(Int(bytes[index]) - Int(other.bytes[index])),
                abs(Int(bytes[index + 1]) - Int(other.bytes[index + 1])),
                abs(Int(bytes[index + 2]) - Int(other.bytes[index + 2])),
                abs(Int(bytes[index + 3]) - Int(other.bytes[index + 3]))
            )
            if delta >= minChannelDelta { changed += 1 }
            index += 4
        }
        return changed
    }
}

private func renderOrbPixels(
    renderer: OrbMetalRenderer,
    style: OrbStyle,
    sizeClass: OrbSizeClass,
    size: Double,
    geometryTime: Double,
    voiceSpectrum: DictationLevelFrame,
    scale: Int = 3,
    tint: OrbTint = .darkFallback,
    palette: OrbPalette? = nil
) throws -> OrbPixelShot {
    let width = max(1, Int((size * Double(scale)).rounded()))
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm,
        width: width,
        height: width,
        mipmapped: false
    )
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    guard let texture = renderer.device.makeTexture(descriptor: descriptor) else {
        throw TestHostError.timeout("failed shared orb texture")
    }
    let frame = OrbGeometry.frame(
        style: style,
        sizeClass: sizeClass,
        size: size,
        geometryTime: geometryTime,
        voiceSpectrum: voiceSpectrum,
        zSorted: false
    )
    let cost = renderer.encodeOffscreen(
        dots: frame.dots,
        designSize: size,
        texture: texture,
        tint: tint,
        waitUntilCompleted: true,
        palette: palette
    )
    guard cost.completed else {
        throw TestHostError.timeout(cost.errorDescription ?? "orb encode did not complete")
    }
    var bytes = [UInt8](repeating: 0, count: width * width * 4)
    bytes.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        texture.getBytes(
            base,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, width),
            mipmapLevel: 0
        )
    }
    return OrbPixelShot(width: width, height: width, bytes: bytes)
}
