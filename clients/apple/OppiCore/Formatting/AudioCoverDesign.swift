import Foundation

/// The cover Oppi draws for an audio file that embeds none: a mesh of two
/// theme accents, a waveform motif, and the title's initial.
///
/// Every choice comes from a stable hash of the track's title and artist, so
/// one file gets the same cover on every surface and every launch, and two
/// files rarely share one. Only the theme's colours vary: the design names
/// accents by index, and the renderer paints them in the current theme.
struct AudioCoverDesign: Hashable, Sendable {
    /// A soft light in the mesh, in unit coordinates of the square.
    struct Glow: Hashable, Sendable {
        let x: Double
        let y: Double
        let radius: Double
        /// 0 is the primary accent, 1 the secondary.
        let accent: Int
    }

    /// Accents the renderer maps to theme colours, in this order: blue,
    /// purple, cyan, green, orange, red, yellow.
    static let accentCount = 7
    static let barCount = 28

    let primaryAccent: Int
    let secondaryAccent: Int
    let glows: [Glow]
    /// Waveform bar heights, 0.15 to 1, smoothed so neighbours read as a wave.
    let bars: [Double]
    /// Gradient direction in radians.
    let angle: Double
    /// The title's first letter (else digit), uppercased; a note without either.
    let initial: String

    init(title: String, artist: String?) {
        var random = SplitMix64(seed: Self.stableHash("\(title)\u{1F}\(artist ?? "")"))
        primaryAccent = Int(random.next() % UInt64(Self.accentCount))
        secondaryAccent = (primaryAccent + 1 + Int(random.next() % UInt64(Self.accentCount - 1)))
            % Self.accentCount
        angle = random.unit() * 2 * .pi
        glows = (0..<3).map { index in
            Glow(
                x: 0.1 + random.unit() * 0.8,
                y: 0.05 + random.unit() * 0.6,
                radius: 0.45 + random.unit() * 0.35,
                accent: index == 1 ? 1 : 0
            )
        }
        let raw = (0..<Self.barCount).map { _ in random.unit() }
        bars = raw.indices.map { index in
            let neighbours = [index - 1, index, index, index + 1].filter(raw.indices.contains)
            let mean = neighbours.map { raw[$0] }.reduce(0, +) / Double(neighbours.count)
            return 0.15 + 0.85 * mean
        }
        initial = Self.initial(of: title)
    }

    static func initial(of title: String) -> String {
        let letter = title.first { $0.isLetter } ?? title.first { $0.isNumber }
        return letter.map { String($0).uppercased() } ?? "♪"
    }

    /// FNV-1a over the UTF-8 bytes: unlike `Hasher`, the same in every process.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

/// A small seeded generator: the same seed gives the same sequence everywhere.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state = state &+ 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// A value in [0, 1).
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }
}
