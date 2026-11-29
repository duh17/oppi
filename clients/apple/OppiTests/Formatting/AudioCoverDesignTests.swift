import Testing
import UIKit
@testable import Oppi

@Suite("Audio cover design")
struct AudioCoverDesignTests {
    @Test func theSameTrackGetsTheSameCover() {
        let first = AudioCoverDesign(title: "Harbor Lights", artist: "Mara Ellison")
        let second = AudioCoverDesign(title: "Harbor Lights", artist: "Mara Ellison")
        #expect(first == second)
    }

    /// The hash is FNV-1a, not `Hasher`: a value pinned here holds in every
    /// process, which is what makes a file's cover the same on every launch.
    @Test func theHashIsStableAcrossProcesses() {
        #expect(AudioCoverDesign.stableHash("") == 0xcbf2_9ce4_8422_2325)
        #expect(AudioCoverDesign.stableHash("a") == 0xaf63_dc4c_8601_ec8c)
    }

    @Test func differentTracksGetDifferentCovers() {
        let titles = ["Harbor Lights", "take-4bit-overlap.wav", "Episode 12", "Field Notes", "Low Tide"]
        let designs = titles.map { AudioCoverDesign(title: $0, artist: nil) }
        #expect(Set(designs).count == titles.count)
        // The artist is part of the seed: two artists' songs of one name differ.
        #expect(AudioCoverDesign(title: "Intro", artist: "A") != AudioCoverDesign(title: "Intro", artist: "B"))
    }

    @Test func itsChoicesStayInRange() {
        for title in ["", "x", "Harbor Lights", "🎵🎶", String(repeating: "long ", count: 80)] {
            let design = AudioCoverDesign(title: title, artist: nil)
            #expect((0..<AudioCoverDesign.accentCount).contains(design.primaryAccent))
            #expect((0..<AudioCoverDesign.accentCount).contains(design.secondaryAccent))
            #expect(design.primaryAccent != design.secondaryAccent)
            #expect(design.bars.count == AudioCoverDesign.barCount)
            #expect(design.bars.allSatisfy { (0.15...1).contains($0) })
        }
    }

    @Test func theInitialIsTheFirstLetterElseDigitElseANote() {
        #expect(AudioCoverDesign.initial(of: "harbor lights") == "H")
        #expect(AudioCoverDesign.initial(of: "01-take.wav") == "T")
        #expect(AudioCoverDesign.initial(of: "¿qué?") == "Q")
        #expect(AudioCoverDesign.initial(of: "2024 — 06") == "2")
        #expect(AudioCoverDesign.initial(of: "🎵 ~") == "♪")
    }

    @MainActor
    @Test func theRendererDrawsTheSamePixelsForTheSameDesign() throws {
        let design = AudioCoverDesign(title: "Harbor Lights", artist: "Mara Ellison")
        let palette = ThemeRuntimeState.currentPalette().ui
        let first = try #require(AudioCoverRenderer.image(design: design, palette: palette, pixelSide: 96).pngData())
        let second = try #require(AudioCoverRenderer.image(design: design, palette: palette, pixelSide: 96).pngData())
        let other = try #require(
            AudioCoverRenderer.image(design: AudioCoverDesign(title: "Episode 12", artist: nil), palette: palette, pixelSide: 96).pngData()
        )
        #expect(first == second)
        #expect(first != other)
    }
}
