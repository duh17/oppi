import Foundation

/// What an audio surface calls a file: the title, artist and album its tags
/// state, else its file name, with the format as secondary detail.
///
/// Built from `MediaInfo` (`GET /files/current/media-info`). Every tag is
/// optional and the server already trims and caps them; a blank one counts as
/// absent, so a file with no usable title keeps its file name.
struct AudioTrackLabel: Equatable, Sendable {
    /// The title tag, else the file name.
    let title: String
    /// Artist and album, joined, when the tags state either.
    let subtitle: String?
    /// Codec and bitrate, such as `MP3 · 320 kbps`, when the headers state a codec.
    let details: String?
    /// The title is the file name: no title tag named it.
    let titleIsFileName: Bool

    init(fileName: String, info: MediaInfo?) {
        let tags = info?.tags
        if let tagTitle = Self.nonBlank(tags?.title) {
            title = tagTitle
            titleIsFileName = false
        } else {
            title = fileName
            titleIsFileName = true
        }
        let credits = [Self.nonBlank(tags?.artist), Self.nonBlank(tags?.album)].compactMap { $0 }
        subtitle = credits.isEmpty ? nil : credits.joined(separator: " — ")
        details = info?.format.flatMap(Self.details)
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func details(_ format: MediaInfo.Format) -> String? {
        guard let codec = nonBlank(format.codec) else { return nil }
        let name = codecNames[codec] ?? codec.uppercased()
        // The server sends whole bits per second; under 0.5 kbit/s rounds to nothing to say.
        guard let bitrate = format.bitrate, bitrate >= 500 else { return name }
        let kbps = Int((Double(bitrate) / 1000).rounded())
        return "\(name) · \(kbps) kbps"
    }

    /// The server's codec families (`audio-duration.ts`) as people name them.
    private static let codecNames: [String: String] = [
        "mp1": "MP1",
        "mp2": "MP2",
        "mp3": "MP3",
        "aac": "AAC",
        "alac": "Apple Lossless",
        "flac": "FLAC",
        "opus": "Opus",
        "pcm": "PCM",
        "pcm_float": "PCM",
        "ac3": "Dolby Digital",
        "eac3": "Dolby Digital Plus",
    ]
}
