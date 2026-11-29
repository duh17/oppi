import Foundation

/// Header-derived audio metadata: `GET /files/current/media-info`.
///
/// Mirrors `MediaInfo` in `server/src/types/workspace-files.ts`. Every field is
/// optional and absent means unknown, so a server that reads fewer structures
/// answers a subset a newer client can show, and an older client ignores keys it
/// does not read.
struct MediaInfo: Codable, Sendable, Equatable {
    /// The audio format read from the container headers.
    struct Format: Codable, Sendable, Equatable {
        /// Codec family: `mp3`, `aac`, `flac`, `pcm`, `alac`, `opus`, ….
        let codec: String
        /// Samples per second, when the container states a plausible rate.
        let sampleRate: Int?
        let channels: Int?
        /// Bits per second.
        let bitrate: Int?
    }

    /// Tags the container states; a malformed tag section reports none.
    struct Tags: Codable, Sendable, Equatable {
        let title: String?
        let artist: String?
        let album: String?
    }

    /// Cover art the file embeds: `GET /files/current/media-artwork` serves
    /// an image of this type. Absent when the file has none the server serves.
    struct Artwork: Codable, Sendable, Equatable {
        /// `image/jpeg` or `image/png`.
        let mimeType: String
    }

    /// Length in seconds, when the headers describe a plausible one.
    let durationSeconds: Double?
    let format: Format?
    let tags: Tags?
    var artwork: Artwork? = nil
}

extension MediaInfo {
    /// Each section decodes on its own: a `format`, `tags` or `artwork` section
    /// this app cannot read (a newer server's shape) costs that section, not the
    /// length or the other sections.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        durationSeconds = try? container.decodeIfPresent(Double.self, forKey: .durationSeconds)
        format = try? container.decodeIfPresent(Format.self, forKey: .format)
        tags = try? container.decodeIfPresent(Tags.self, forKey: .tags)
        artwork = try? container.decodeIfPresent(Artwork.self, forKey: .artwork)
    }
}
