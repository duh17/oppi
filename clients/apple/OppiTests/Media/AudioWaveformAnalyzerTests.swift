import Foundation
import Testing
@testable import Oppi

@Suite("Audio waveform analyzer")
struct AudioWaveformAnalyzerTests {
    /// 16-bit mono PCM: silence, then a 440 Hz tone at `amplitude`, then a tone at half of it.
    private func wav(seconds: [(amplitude: Double, duration: Double)], sampleRate: Int = 8_000) throws -> URL {
        var samples = Data()
        for segment in seconds {
            for index in 0..<Int(segment.duration * Double(sampleRate)) {
                let value = segment.amplitude * sin(2 * .pi * 440 * Double(index) / Double(sampleRate))
                withUnsafeBytes(of: Int16(value * Double(Int16.max)).littleEndian) { samples.append(contentsOf: $0) }
            }
        }
        var data = Data()
        func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + samples.count)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(samples.count)
        data.append(samples)
        let url = FileManager.default.temporaryDirectory.appending(path: "waveform-test-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }

    @Test func levelsFollowLoudnessOverTheFile() async throws {
        let url = try wav(seconds: [(0, 2), (0.8, 2), (0.4, 2)])
        defer { try? FileManager.default.removeItem(at: url) }

        let levels = try await AudioWaveformAnalyzer.levels(of: url, binCount: 30)
        #expect(levels.count == 30)
        let silent = levels[1..<9], loud = levels[11..<19], half = levels[21..<29]
        #expect(silent.allSatisfy { $0 < 0.05 }, "\(silent)")
        #expect(loud.allSatisfy { $0 > 0.9 }, "\(loud)")
        #expect(half.allSatisfy { $0 > 0.4 && $0 < 0.6 }, "\(half)")
    }

    @Test func aSilentFileHasFlatLevels() async throws {
        let url = try wav(seconds: [(0, 1)])
        defer { try? FileManager.default.removeItem(at: url) }
        let levels = try await AudioWaveformAnalyzer.levels(of: url, binCount: 10)
        #expect(levels == Array(repeating: 0, count: 10))
    }

    @Test func aFileThatIsNotAudioFails() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "waveform-test-\(UUID().uuidString).wav")
        try Data("not audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: (any Error).self) {
            try await AudioWaveformAnalyzer.levels(of: url)
        }
    }
}
